// Interior-mapped high-rise: every facade is one flat quad (two triangles). The rooms behind
// the windows are ray-traced per fragment through a world-space floor plan (see "Floor plan"):
// procedural wallpaper, floors, furniture, doors, curtains and lamps, seeded by integer hashes.
//
// Two pipelines share this module:
//   vs_sky / fs_sky          fullscreen triangle: sky, sun, stars and the ground plaza.
//   vs_building / fs_building the building's five quads (four facades and the roof).
//
// All colours are linear; the target is sRGB, so the hardware encodes on store.

struct Globals {
    view_proj: mat4x4<f32>,
    // xyz: eye in world space. w: seconds since start (TV flicker).
    eye: vec4<f32>,
    // xyz: camera right. w: tan(fov_y / 2) * aspect.
    cam_right: vec4<f32>,
    // xyz: camera up. w: tan(fov_y / 2).
    cam_up: vec4<f32>,
    // xyz: camera forward. w: exposure.
    cam_fwd: vec4<f32>,
    // xyz: direction towards the sun. w: daylight in [0, 1].
    sun: vec4<f32>,
    // x: half width (along x), y: half depth (along z), z: height (metres); w: open-plan fraction.
    building: vec4<f32>,
    // x: cell width, y: cell (storey) height, z: seed, w: fraction of rooms with lights on.
    cell: vec4<f32>,
    // x: glass reflectivity, y: furniture on, z: curtains on, w: wireframe overlay on.
    look: vec4<f32>,
    // x: interior mapping on (0 = show the wallpaper as a flat decal). y: fraction of walls with doors.
    mode: vec4<f32>,
}

@group(0) @binding(0) var<uniform> g: Globals;

const PI: f32 = 3.14159265;

// Glass sits this far behind the facade plane; the window reveal (jamb) fills the gap.
const INSET: f32 = 0.18;
// Window opening inside a cell, in metres from the cell's lower-left corner.
const WIN_X: f32 = 0.42;
const SILL_Y: f32 = 0.85;
const HEAD_GAP: f32 = 0.35;

// Hashing

fn pcg(v: u32) -> u32 {
    let state = v * 747796405u + 2891336453u;
    let word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

fn hash3(a: i32, b: i32, c: u32) -> u32 {
    return pcg(bitcast<u32>(a) ^ pcg(bitcast<u32>(b) ^ pcg(c)));
}

// The k-th uniform random number in [0, 1) of a room seeded with h.
fn rnd(h: u32, k: u32) -> f32 {
    return f32(pcg(h ^ (k * 0x9E3779B9u)) >> 8u) / 16777216.0;
}

fn hash2f(p: vec2<f32>) -> f32 {
    let q = vec2<i32>(floor(p));
    return f32(hash3(q.x, q.y, 17u) >> 8u) / 16777216.0;
}

// Sky

fn daylight() -> f32 {
    return g.sun.w;
}

// Amount of sunset colour: high while the sun is near the horizon.
fn dusk() -> f32 {
    return clamp(1.0 - abs(g.sun.y) * 3.5, 0.0, 1.0);
}

fn sun_color() -> vec3<f32> {
    return mix(vec3<f32>(1.0, 0.95, 0.88), vec3<f32>(1.0, 0.45, 0.18), dusk()) * 1.7;
}

// Light the sky casts on an upward-facing surface.
fn sky_ambient() -> vec3<f32> {
    let night = vec3<f32>(0.010, 0.014, 0.030);
    let day = vec3<f32>(0.20, 0.25, 0.34);
    return mix(night, day, daylight()) + vec3<f32>(0.20, 0.08, 0.03) * dusk() * daylight();
}

fn sky(d: vec3<f32>) -> vec3<f32> {
    let day = daylight();
    let up = max(d.y, 0.0);
    let horizon_band = pow(1.0 - up, 4.0);

    let zenith = mix(vec3<f32>(0.002, 0.004, 0.012), vec3<f32>(0.10, 0.25, 0.70), day);
    let horizon = mix(vec3<f32>(0.020, 0.025, 0.060), vec3<f32>(0.55, 0.70, 0.92), day);
    var col = mix(zenith, horizon, horizon_band);

    // Sunset glow around the sun's azimuth.
    let towards_sun = max(dot(d, g.sun.xyz), 0.0);
    let glow = vec3<f32>(1.0, 0.38, 0.12) * dusk() * (0.25 + 0.75 * pow(towards_sun, 3.0));
    col += glow * pow(1.0 - up, 6.0) * smoothstep(-0.35, 0.05, g.sun.y);

    // Sun disc and halo.
    col += sun_color() * (smoothstep(0.9993, 0.9997, towards_sun) * 8.0 + pow(towards_sun, 200.0) * 0.6)
        * step(-0.02, g.sun.y);

    // Stars, fading in after dusk.
    let star_uv = d.xz / (d.y + 0.25) * 140.0;
    let star = step(0.9975, hash2f(star_uv)) * hash2f(star_uv + 7.0);
    col += vec3<f32>(star) * (1.0 - smoothstep(0.0, 0.25, day)) * smoothstep(0.05, 0.3, d.y) * 0.8;

    // Below the horizon (reflections): a dark city haze.
    let below = mix(vec3<f32>(0.015, 0.014, 0.018), vec3<f32>(0.16, 0.16, 0.17), day);
    return mix(col, below, smoothstep(0.0, -0.08, d.y));
}

fn tonemap(c: vec3<f32>) -> vec3<f32> {
    let x = c * g.cam_fwd.w;
    return clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), vec3<f32>(0.0), vec3<f32>(1.0));
}

fn fog(col: vec3<f32>, dir: vec3<f32>, dist: f32) -> vec3<f32> {
    let haze = sky(normalize(vec3<f32>(dir.x, 0.02, dir.z)));
    return mix(col, haze, 1.0 - exp(-dist * 0.0016));
}

// Ray against an axis-aligned box. Returns (t_near, t_far); a hit when near < far and far > 0.
fn ray_box(ro: vec3<f32>, inv_rd: vec3<f32>, mn: vec3<f32>, mx: vec3<f32>) -> vec2<f32> {
    let t0 = (mn - ro) * inv_rd;
    let t1 = (mx - ro) * inv_rd;
    let tn = min(t0, t1);
    let tf = max(t0, t1);
    return vec2<f32>(max(max(tn.x, tn.y), tn.z), min(min(tf.x, tf.y), tf.z));
}

fn safe_inv(rd: vec3<f32>) -> vec3<f32> {
    let e = 1e-5;
    let r = select(rd, sign(rd) * e + vec3<f32>(e) * step(abs(rd), vec3<f32>(0.0)), abs(rd) < vec3<f32>(e));
    return 1.0 / r;
}

// Sky pass

struct SkyOut {
    @builtin(position) clip: vec4<f32>,
    @location(0) ndc: vec2<f32>,
}

@vertex
fn vs_sky(@builtin(vertex_index) i: u32) -> SkyOut {
    let p = vec2<f32>(f32((i << 1u) & 2u), f32(i & 2u)) * 2.0 - 1.0;
    var out: SkyOut;
    out.clip = vec4<f32>(p, 0.0, 1.0);
    out.ndc = p;
    return out;
}

fn building_min() -> vec3<f32> {
    return vec3<f32>(-g.building.x, 0.0, -g.building.y);
}

fn building_max() -> vec3<f32> {
    return vec3<f32>(g.building.x, g.building.z, g.building.y);
}

// Paved plaza around the tower, with the tower's sun shadow and contact darkening.
fn ground(p: vec3<f32>) -> vec3<f32> {
    let tile = floor(p.xz / 1.5);
    let f = fract(p.xz / 1.5);
    let grout = step(0.04, f.x) * step(0.04, f.y);
    let shade = 0.85 + 0.3 * hash2f(tile);
    var albedo = vec3<f32>(0.30, 0.29, 0.28) * shade * mix(0.55, 1.0, grout);

    // Sun shadow: is the tower between this point and the sun?
    let sd = g.sun.xyz;
    let hit = ray_box(p + vec3<f32>(0.0, 0.01, 0.0), safe_inv(sd), building_min(), building_max());
    let lit = select(1.0, 0.0, hit.x < hit.y && hit.y > 0.0);

    // Contact darkening near the walls.
    let q = abs(p.xz) - g.building.xy;
    let edge = length(max(q, vec2<f32>(0.0))) + min(max(q.x, q.y), 0.0);
    let ao = mix(0.35, 1.0, smoothstep(0.0, 6.0, edge));

    // Night: warm spill from the lobby and street lights.
    let spill = vec3<f32>(1.0, 0.62, 0.30) * 0.25 * exp(-edge * 0.35) * (1.0 - daylight());

    let direct = sun_color() * max(sd.y, 0.0) * lit;
    return albedo * (direct + sky_ambient() * ao) + albedo * spill;
}

@fragment
fn fs_sky(in: SkyOut) -> @location(0) vec4<f32> {
    let d = normalize(g.cam_fwd.xyz + in.ndc.x * g.cam_right.xyz * g.cam_right.w
        + in.ndc.y * g.cam_up.xyz * g.cam_up.w);
    var col = sky(d);
    if d.y < 0.0 {
        let t = -g.eye.y / d.y;
        let p = g.eye.xyz + d * t;
        col = fog(ground(p), d, t);
    }

    return vec4<f32>(tonemap(col), 1.0);
}

// Building pass

// One planar face of the tower. `tangent` runs along the facade, `bitangent` upwards (on the
// roof: away from the front facade), `normal` points out of the building.
struct Face {
    origin: vec3<f32>,
    tangent: vec3<f32>,
    bitangent: vec3<f32>,
    normal: vec3<f32>,
    size: vec2<f32>,
}

fn face(i: u32) -> Face {
    let hw = g.building.x;
    let hd = g.building.y;
    let h = g.building.z;
    let up = vec3<f32>(0.0, 1.0, 0.0);
    var f: Face;
    switch i {
        case 0u: {
            f = Face(vec3<f32>(-hw, 0.0, hd), vec3<f32>(1.0, 0.0, 0.0), up, vec3<f32>(0.0, 0.0, 1.0), vec2<f32>(2.0 * hw, h));
        }
        case 1u: {
            f = Face(vec3<f32>(hw, 0.0, hd), vec3<f32>(0.0, 0.0, -1.0), up, vec3<f32>(1.0, 0.0, 0.0), vec2<f32>(2.0 * hd, h));
        }
        case 2u: {
            f = Face(vec3<f32>(hw, 0.0, -hd), vec3<f32>(-1.0, 0.0, 0.0), up, vec3<f32>(0.0, 0.0, -1.0), vec2<f32>(2.0 * hw, h));
        }
        case 3u: {
            f = Face(vec3<f32>(-hw, 0.0, -hd), vec3<f32>(0.0, 0.0, 1.0), up, vec3<f32>(-1.0, 0.0, 0.0), vec2<f32>(2.0 * hd, h));
        }
        default: {
            f = Face(vec3<f32>(-hw, h, hd), vec3<f32>(1.0, 0.0, 0.0), vec3<f32>(0.0, 0.0, -1.0), up, vec2<f32>(2.0 * hw, 2.0 * hd));
        }
    }

    return f;
}

struct BuildingOut {
    @builtin(position) clip: vec4<f32>,
    @location(0) world: vec3<f32>,
    @location(1) @interpolate(flat) face: u32,
}

@vertex
fn vs_building(@builtin(vertex_index) i: u32) -> BuildingOut {
    let corners = array<vec2<f32>, 6>(
        vec2<f32>(0.0, 0.0), vec2<f32>(1.0, 0.0), vec2<f32>(1.0, 1.0),
        vec2<f32>(0.0, 0.0), vec2<f32>(1.0, 1.0), vec2<f32>(0.0, 1.0),
    );
    let fi = i / 6u;
    let f = face(fi);
    let c = corners[i % 6u] * f.size;
    let world = f.origin + f.tangent * c.x + f.bitangent * c.y;

    var out: BuildingOut;
    out.clip = g.view_proj * vec4<f32>(world, 1.0);
    out.world = world;
    out.face = fi;
    return out;
}

// Room contents

// A piece of furniture: an axis-aligned box in room space (x along the facade, y up, z into
// the room from the glass). `mat`: 0 matte, 1 glowing screen, 2 books, 3 plant, 4 bedding.
struct Item {
    mn: vec3<f32>,
    mx: vec3<f32>,
    col: vec3<f32>,
    mat: u32,
}

fn item(x0: f32, x1: f32, y0: f32, y1: f32, z0: f32, z1: f32, col: vec3<f32>, mat: u32) -> Item {
    return Item(vec3<f32>(x0, y0, z0), vec3<f32>(x1, y1, z1), col, mat);
}

fn palette(k: f32) -> vec3<f32> {
    // Soft interior colours: cream, sage, dusty blue, terracotta, warm grey, mustard, plum.
    let i = u32(k * 7.0);
    switch i {
        case 0u: { return vec3<f32>(0.78, 0.72, 0.60); }
        case 1u: { return vec3<f32>(0.45, 0.55, 0.42); }
        case 2u: { return vec3<f32>(0.40, 0.50, 0.64); }
        case 3u: { return vec3<f32>(0.70, 0.42, 0.32); }
        case 4u: { return vec3<f32>(0.58, 0.56, 0.54); }
        case 5u: { return vec3<f32>(0.80, 0.62, 0.28); }
        default: { return vec3<f32>(0.50, 0.36, 0.48); }
    }
}

fn fabric(k: f32) -> vec3<f32> {
    let i = u32(k * 6.0);
    switch i {
        case 0u: { return vec3<f32>(0.18, 0.22, 0.35); }
        case 1u: { return vec3<f32>(0.55, 0.20, 0.16); }
        case 2u: { return vec3<f32>(0.25, 0.38, 0.30); }
        case 3u: { return vec3<f32>(0.62, 0.58, 0.50); }
        case 4u: { return vec3<f32>(0.20, 0.20, 0.22); }
        default: { return vec3<f32>(0.70, 0.52, 0.22); }
    }
}

const WOOD: vec3<f32> = vec3<f32>(0.42, 0.27, 0.15);
const DARK: vec3<f32> = vec3<f32>(0.06, 0.06, 0.07);
const WHITE: vec3<f32> = vec3<f32>(0.80, 0.80, 0.78);

// The k-th piece of furniture (k in 0..4) of a room. `kind` picks the layout:
// 0 living room, 1 bedroom, 2 office, 3 kitchen, 4 TV lounge.
fn furniture(h: u32, k: u32, size: vec3<f32>) -> Item {
    let w = size.x;
    let d = size.z;
    let cx = w * mix(0.38, 0.62, rnd(h, 20u));
    let kind = u32(rnd(h, 1u) * 5.0);
    let cloth = fabric(rnd(h, 21u));
    let accent = fabric(rnd(h, 22u));

    switch kind {
        case 0u: {
            switch k {
                case 0u: { return item(cx - 1.0, cx + 1.0, 0.0, 0.45, d - 0.95, d - 0.05, cloth, 0u); }
                case 1u: { return item(cx - 1.0, cx + 1.0, 0.0, 0.88, d - 0.30, d - 0.05, cloth * 0.85, 0u); }
                case 2u: { return item(cx - 0.55, cx + 0.55, 0.0, 0.40, d - 2.0, d - 1.45, WOOD, 0u); }
                default: { return item(0.15, 0.55, 0.0, 1.45, d - 0.65, d - 0.25, vec3<f32>(0.20, 0.42, 0.18), 3u); }
            }
        }
        case 1u: {
            switch k {
                case 0u: { return item(cx - 0.85, cx + 0.85, 0.0, 0.52, d - 2.1, d - 0.05, vec3<f32>(0.85, 0.83, 0.80), 4u); }
                case 1u: { return item(cx - 0.9, cx + 0.9, 0.0, 1.05, d - 0.12, d - 0.02, accent, 0u); }
                case 2u: { return item(cx + 0.95, cx + 1.4, 0.0, 0.55, d - 0.5, d - 0.05, WOOD, 0u); }
                default: { return item(0.05, 0.65, 0.0, 2.1, d * 0.25, d * 0.25 + 1.2, WHITE * 0.9, 0u); }
            }
        }
        case 2u: {
            switch k {
                case 0u: { return item(cx - 0.8, cx + 0.8, 0.0, 0.75, d - 0.8, d - 0.05, WHITE, 0u); }
                case 1u: { return item(cx - 0.35, cx + 0.35, 0.82, 1.25, d - 0.36, d - 0.30, vec3<f32>(0.3, 0.6, 1.0), 1u); }
                case 2u: { return item(w - 0.42, w - 0.05, 0.0, 2.2, d * 0.15, d * 0.15 + 1.6, WOOD, 2u); }
                default: { return item(cx - 0.25, cx + 0.25, 0.0, 0.95, d - 1.35, d - 0.9, DARK, 0u); }
            }
        }
        case 3u: {
            switch k {
                case 0u: { return item(0.05, w - 0.05, 0.0, 0.9, d - 0.65, d - 0.05, WHITE, 0u); }
                case 1u: { return item(0.05, w - 0.05, 1.5, 2.25, d - 0.38, d - 0.05, accent * 1.3, 0u); }
                case 2u: { return item(w - 0.85, w - 0.08, 0.0, 1.95, d - 0.75, d - 0.04, vec3<f32>(0.75, 0.76, 0.78), 0u); }
                default: { return item(cx - 0.6, cx + 0.6, 0.0, 0.76, d * 0.35, d * 0.35 + 0.85, WOOD, 0u); }
            }
        }
        default: {
            switch k {
                case 0u: { return item(cx - 0.9, cx + 0.9, 0.0, 0.48, d - 0.45, d - 0.05, WOOD * 0.6, 0u); }
                case 1u: { return item(cx - 0.75, cx + 0.75, 0.70, 1.52, d - 0.14, d - 0.08, vec3<f32>(0.5, 0.7, 1.0), 1u); }
                case 2u: { return item(cx - 1.0, cx + 1.0, 0.0, 0.85, 0.9, 1.75, cloth, 0u); }
                default: { return item(0.2, 0.9, 0.0, 0.8, d - 1.9, d - 1.2, accent, 0u); }
            }
        }
    }
}

// What a view ray sees in the room: surface position, normal, albedo and own light.
struct Hit {
    p: vec3<f32>,
    n: vec3<f32>,
    albedo: vec3<f32>,
    emit: vec3<f32>,
}

fn lamp_color(h: u32) -> vec3<f32> {
    let warm = vec3<f32>(1.0, 0.72, 0.42);
    let cool = vec3<f32>(0.82, 0.90, 1.0);
    return mix(warm, cool, step(0.75, rnd(h, 3u))) * mix(0.8, 1.4, rnd(h, 4u));
}

fn lights_on(h: u32) -> bool {
    return rnd(h, 2u) < g.cell.w;
}

// Wallpaper on the back and side walls. `u` runs along the wall, `y` up.
fn wall_albedo(h: u32, u: f32, y: f32) -> vec3<f32> {
    let base = palette(rnd(h, 5u));
    let style = u32(rnd(h, 6u) * 4.0);
    switch style {
        case 0u: { return base * mix(0.88, 1.0, step(0.5, fract(u * 5.0))); }
        case 1u: {
            // Wainscoting: darker panel below the dado rail.
            return select(base, base * 0.7, y < 0.95) * select(1.0, 0.6, abs(y - 0.95) < 0.025);
        }
        case 2u: {
            let dots = length(fract(vec2<f32>(u, y) * 4.0) - 0.5);
            return base * mix(0.85, 1.0, smoothstep(0.12, 0.16, dots));
        }
        default: { return base; }
    }
}

// A framed picture on the room's back wall. `u` runs along the wall, `y` up from the floor.
fn back_wall(h: u32, u: f32, y: f32, len: f32) -> vec3<f32> {
    let col = wall_albedo(h, u, y);
    let art_x = len * mix(0.3, 0.7, rnd(h, 7u));
    let art = abs(vec2<f32>(u - art_x, y - 1.75)) - vec2<f32>(0.45, 0.32);
    if max(art.x, art.y) >= 0.0 {
        return col;
    }

    let paint = mix(palette(rnd(h, 8u)), fabric(rnd(h, 9u)), smoothstep(-0.3, 0.3, u - art_x + (y - 1.75) * 1.5));
    return select(paint, DARK, max(art.x, art.y) > -0.04);
}

fn floor_albedo(h: u32, p: vec3<f32>) -> vec3<f32> {
    if rnd(h, 12u) < 0.6 {
        // Wooden planks, each with its own tone and staggered joints.
        let plank = floor(p.x / 0.2);
        let tone = 0.75 + 0.4 * hash2f(vec2<f32>(plank, f32(h & 255u)));
        let joint = fract(p.z / 1.8 + hash2f(vec2<f32>(plank, 3.0)));
        let seam = step(0.03, fract(p.x / 0.2)) * step(0.01, joint);
        return WOOD * tone * mix(0.55, 1.0, seam);
    }

    let carpet = palette(rnd(h, 13u)) * 0.6;
    return carpet * (0.95 + 0.05 * hash2f(p.xz * 40.0));
}

// Surface colour of a piece of furniture at `p` (room space) for material `it.mat`.
fn item_albedo(it: Item, p: vec3<f32>, n: vec3<f32>, h: u32) -> Hit {
    var hit: Hit;
    hit.p = p;
    hit.n = n;
    hit.albedo = it.col;
    hit.emit = vec3<f32>(0.0);
    switch it.mat {
        case 1u: {
            // A screen: bright while the room is lit.
            hit.albedo = DARK;
            let inner = all(p.xy > it.mn.xy + 0.04) && all(p.xy < it.mx.xy - 0.04);
            if lights_on(h) && inner && abs(n.z) > 0.5 {
                let flicker = 0.75 + 0.25 * sin(g.eye.w * (3.0 + rnd(h, 30u) * 5.0) + p.x * 2.0);
                hit.emit = it.col * 1.6 * flicker;
            }
        }
        case 2u: {
            // Bookshelf: rows of coloured spines.
            let row = floor(p.y / 0.42);
            let spine = floor(p.z / 0.06);
            let book = fabric(hash2f(vec2<f32>(row, spine) + f32(h & 63u)));
            let gap = step(0.08, fract(p.y / 0.42));
            hit.albedo = select(it.col, mix(it.col * 0.5, book, gap), n.x < -0.5);
        }
        case 3u: {
            // Potted plant: leafy noise on top of a pot.
            let leaf = hash2f(p.xy * 18.0 + p.z * 7.0);
            hit.albedo = select(it.col * (0.6 + 0.6 * leaf), vec3<f32>(0.45, 0.25, 0.15), p.y < 0.4);
        }
        case 4u: {
            // Bed: duvet with a folded top band.
            hit.albedo = select(it.col, fabric(rnd(h, 23u)), p.z < it.mn.z + 1.2);
        }
        default: {}
    }

    return hit;
}

fn box_normal(p: vec3<f32>, mn: vec3<f32>, mx: vec3<f32>) -> vec3<f32> {
    let c = (mn + mx) * 0.5;
    let e = (mx - mn) * 0.5;
    let q = (p - c) / max(e, vec3<f32>(1e-3));
    let a = abs(q);
    if a.x > a.y && a.x > a.z {
        return vec3<f32>(sign(q.x), 0.0, 0.0);
    }

    if a.y > a.z {
        return vec3<f32>(0.0, sign(q.y), 0.0);
    }

    return vec3<f32>(0.0, 0.0, sign(q.z));
}

// Corner darkening: surfaces get darker near the edges of the room box they touch.
// `p` is relative to the room's minimum corner, `size` the room's extent.
fn room_ao(p: vec3<f32>, n: vec3<f32>, size: vec3<f32>) -> f32 {
    let edge = min(p, size - p);
    let far = vec3<f32>(9.0);
    let d = select(edge, far, abs(n) > vec3<f32>(0.5));
    let s = smoothstep(vec3<f32>(0.0), vec3<f32>(0.7), d);
    return (0.55 + 0.45 * s.x) * (0.55 + 0.45 * s.y) * (0.55 + 0.45 * s.z);
}

// Floor plan
//
// Every storey's footprint is a grid of squares, CELL_WIDTH on a side, aligned with the
// window columns. Each 2x2 block of squares is one, two or four rooms, picked by a hash of
// the block. Rooms, their doors and their contents live in world space, so a room looks the
// same through each of its windows (a corner room has windows on two facades, an end room of
// a one-room-wide tower on three) and through the doors of its neighbours.

const DOOR_W: f32 = 0.9;
const DOOR_H: f32 = 2.1;

// One room: a world-space box on one storey.
struct Room {
    mn: vec3<f32>,
    mx: vec3<f32>,
    // Seeds wallpaper, floor, lamp and furniture.
    h: u32,
    // Wall the furniture stands against, the one facing the tower's core: 0 +x, 1 -x, 2 +z, 3 -z.
    back: u32,
}

fn seed() -> u32 {
    return u32(g.cell.z);
}

// Squares along x and z.
fn grid_size() -> vec2<i32> {
    return max(vec2<i32>(round(g.building.xy * 2.0 / g.cell.x)), vec2<i32>(1));
}

// The square under world position `p`.
fn grid_cell(p: vec3<f32>) -> vec2<i32> {
    let c = vec2<i32>(floor((p.xz + g.building.xy) / g.cell.x));
    return clamp(c, vec2<i32>(0), grid_size() - 1);
}

// The room that contains square `c` on `storey`.
fn room_at(c: vec2<i32>, storey: i32) -> Room {
    let n = grid_size();
    let block = c / 2;
    let bh = hash3(block.x, block.y, u32(storey) * 7919u + seed());
    var merge = 0u;
    if rnd(bh, 0u) < g.building.w {
        // 1: two squares along x, 2: two along z, 3: all four.
        merge = 1u + min(u32(rnd(bh, 1u) * 3.0), 2u);
    }

    var lo = c;
    var hi = c + 1;
    if (merge & 1u) != 0u {
        lo.x = block.x * 2;
        hi.x = min(block.x * 2 + 2, n.x);
    }

    if (merge & 2u) != 0u {
        lo.y = block.y * 2;
        hi.y = min(block.y * 2 + 2, n.y);
    }

    let cw = g.cell.x;
    let fy = f32(storey) * g.cell.y;
    var r: Room;
    r.mn = vec3<f32>(f32(lo.x) * cw - g.building.x, fy, f32(lo.y) * cw - g.building.y);
    r.mx = vec3<f32>(f32(hi.x) * cw - g.building.x, fy + g.cell.y, f32(hi.y) * cw - g.building.y);
    r.h = hash3(lo.x, lo.y, u32(storey) * 104729u + seed() * 31u + 5u);

    let centre = (r.mn.xz + r.mx.xz) * 0.5 / g.building.xy;
    if abs(centre.x) > abs(centre.y) {
        r.back = select(0u, 1u, centre.x > 0.0);
    } else {
        r.back = select(2u, 3u, centre.y > 0.0);
    }

    return r;
}

// World position to the room's furniture space: x along the back wall, y up from the floor,
// z towards the back wall.
fn to_room(p: vec3<f32>, r: Room) -> vec3<f32> {
    let a = p - r.mn;
    let b = r.mx - p;
    switch r.back {
        case 0u: { return vec3<f32>(a.z, a.y, a.x); }
        case 1u: { return vec3<f32>(b.z, a.y, b.x); }
        case 2u: { return vec3<f32>(b.x, a.y, a.z); }
        default: { return vec3<f32>(a.x, a.y, b.z); }
    }
}

// A world direction in furniture space (see `to_room`).
fn dir_to_room(d: vec3<f32>, back: u32) -> vec3<f32> {
    switch back {
        case 0u: { return vec3<f32>(d.z, d.y, d.x); }
        case 1u: { return vec3<f32>(-d.z, d.y, -d.x); }
        case 2u: { return vec3<f32>(-d.x, d.y, d.z); }
        default: { return vec3<f32>(d.x, d.y, -d.z); }
    }
}

// A furniture-space direction back in world space; inverse of `dir_to_room`.
fn dir_from_room(n: vec3<f32>, back: u32) -> vec3<f32> {
    switch back {
        case 0u: { return vec3<f32>(n.z, n.y, n.x); }
        case 1u: { return vec3<f32>(-n.z, n.y, -n.x); }
        case 2u: { return vec3<f32>(-n.x, n.y, n.z); }
        default: { return vec3<f32>(n.x, n.y, -n.z); }
    }
}

// The room's extent in furniture space.
fn room_size(r: Room) -> vec3<f32> {
    let e = r.mx - r.mn;
    return select(e, e.zyx, r.back < 2u);
}

// Signed distance from `q` to the rectangle [lo, hi]; negative inside.
fn rect_dist(q: vec2<f32>, lo: vec2<f32>, hi: vec2<f32>) -> f32 {
    let d = abs(q - (lo + hi) * 0.5) - (hi - lo) * 0.5;
    return max(d.x, d.y);
}

// Left edge of the door in an interior wall segment, in metres from the segment's start, or
// -1 without a door. The segment is keyed by the wall, not the room, so both sides agree.
// axis 0: a wall across x at grid line `line`; axis 1: across z. `seg` counts squares along it.
fn door_at(axis: u32, line: i32, seg: i32, storey: i32) -> f32 {
    let h = hash3(line, seg, (u32(storey) * 2u + axis) * 6151u + seed());
    if rnd(h, 0u) >= g.mode.y {
        return -1.0;
    }

    return mix(0.3, g.cell.x - DOOR_W - 0.3, rnd(h, 1u));
}

// The opening in the wall at `p`: x is the signed distance to it in the wall's plane
// (negative inside, 1e3 if the segment has none), y is 1 for a window in an outer wall.
fn opening(p: vec3<f32>, axis: u32, storey: i32) -> vec2<f32> {
    let along = select(p.x + g.building.x, p.z + g.building.y, axis == 0u);
    let across = select(p.z + g.building.y, p.x + g.building.x, axis == 0u);
    let n = grid_size();
    let line = i32(round(across / g.cell.x));
    let seg = i32(floor(along / g.cell.x));
    let q = vec2<f32>(along - f32(seg) * g.cell.x, p.y - f32(storey) * g.cell.y);

    if line <= 0 || line >= select(n.y, n.x, axis == 0u) {
        let lo = vec2<f32>(WIN_X, SILL_Y);
        let hi = vec2<f32>(g.cell.x - WIN_X, g.cell.y - HEAD_GAP);
        return vec2<f32>(rect_dist(q, lo, hi), 1.0);
    }

    let d = door_at(axis, line, seg, storey);
    if d < 0.0 {
        return vec2<f32>(1e3, 0.0);
    }

    return vec2<f32>(rect_dist(q, vec2<f32>(d, -1.0), vec2<f32>(d + DOOR_W, DOOR_H)), 0.0);
}

// Direct sun on a world-space point of room `r`: a ray from `p` towards the sun that leaves
// the room through a window of an outer wall lets the sun in. This throws window-shaped
// patches of light onto floors and walls that move with the time of day. Furniture and
// curtains do not block it.
fn sun_patch(p: vec3<f32>, n: vec3<f32>, r: Room) -> vec3<f32> {
    let s = g.sun.xyz;
    let ndl = dot(n, s);
    if s.y <= 0.0 || ndl <= 0.0 {
        return vec3<f32>(0.0);
    }

    let o = p + n * 0.002;
    let inv = safe_inv(s);
    let tf = max((r.mn - o) * inv, (r.mx - o) * inv);
    let t = min(min(tf.x, tf.y), tf.z);
    if t == tf.y {
        return vec3<f32>(0.0);
    }

    let storey = i32(round(r.mn.y / g.cell.y));
    let w = opening(o + s * t, select(1u, 0u, t == tf.x), storey);
    if w.y < 0.5 {
        return vec3<f32>(0.0);
    }

    return sun_color() * ndl * (1.0 - smoothstep(-0.04, 0.0, w.x));
}

// Lamp and daylight on a world-space hit inside room `r`.
fn light_room(hit: Hit, r: Room, ao: f32) -> vec3<f32> {
    let lamp = vec3<f32>((r.mn.x + r.mx.x) * 0.5, r.mx.y - 0.15, (r.mn.z + r.mx.z) * 0.5);
    let l = lamp - hit.p;
    let dist2 = dot(l, l);
    let ndl = max(dot(hit.n, normalize(l)), 0.0);
    let on = select(0.0, 1.0, lights_on(r.h));
    // Bigger rooms get a brighter lamp, so open-plan rooms stay lit at the far end.
    let area = (r.mx.x - r.mn.x) * (r.mx.z - r.mn.z);
    let falloff = 0.3 * min(1.0, 13.0 / area);
    let lamp_light = lamp_color(r.h) * on * (ndl * 0.8 + 0.2) * 1.5 / (1.0 + dist2 * falloff);

    // Daylight through the windows, weaker the further from the facade.
    let from_facade = min(g.building.x - abs(hit.p.x), g.building.y - abs(hit.p.z));
    let fade = mix(1.0, 0.25, clamp(from_facade / 6.0, 0.0, 1.0));
    let window_light = mix(sky_ambient(), vec3<f32>(dot(sky_ambient(), vec3<f32>(0.333))), 0.6) * 1.1 * fade;

    let sun = sun_patch(hit.p, hit.n, r);

    return hit.albedo * ((lamp_light + window_light + vec3<f32>(0.004)) * ao + sun) + hit.emit;
}

// Nearest furniture of room `r` along the ray closer than `t_max`, as (t, index); index 99
// when none. The ray is in world space; furniture lives in the room's furniture space.
fn nearest_item(ro: vec3<f32>, rd: vec3<f32>, r: Room, t_max: f32) -> vec2<f32> {
    let ro_l = to_room(ro, r);
    let inv = safe_inv(dir_to_room(rd, r.back));
    let size = room_size(r);
    var best = vec2<f32>(t_max, 99.0);
    for (var k = 0u; k < 4u; k++) {
        let it = furniture(r.h, k, size);
        let t = ray_box(ro_l, inv, it.mn, it.mx);
        if t.x < t.y && t.x > 0.0 && t.x < best.x {
            best = vec2<f32>(t.x, f32(k));
        }
    }

    return best;
}

// Shade furniture piece `k` of room `r` where the world ray meets it at `t`.
fn shade_item(ro: vec3<f32>, rd: vec3<f32>, r: Room, k: u32, t: f32) -> vec3<f32> {
    let it = furniture(r.h, k, room_size(r));
    let p_l = to_room(ro, r) + dir_to_room(rd, r.back) * t;
    var hit = item_albedo(it, p_l, box_normal(p_l, it.mn, it.mx), r.h);
    hit.p = ro + rd * t;
    hit.n = dir_from_room(hit.n, r.back);
    return light_room(hit, r, mix(0.55, 1.0, smoothstep(0.0, 0.35, p_l.y)));
}

// Floor or ceiling of room `r` at world position `p`.
fn shade_slab(p: vec3<f32>, rd: vec3<f32>, r: Room) -> vec3<f32> {
    var hit: Hit;
    hit.p = p;
    hit.emit = vec3<f32>(0.0);
    if rd.y < 0.0 {
        hit.n = vec3<f32>(0.0, 1.0, 0.0);
        hit.albedo = floor_albedo(r.h, p);
    } else {
        hit.n = vec3<f32>(0.0, -1.0, 0.0);
        hit.albedo = vec3<f32>(0.82, 0.81, 0.78);
        let lamp = length(p.xz - (r.mn.xz + r.mx.xz) * 0.5);
        if lights_on(r.h) && lamp < 0.28 {
            hit.emit = lamp_color(r.h) * 4.0;
        }
    }

    return light_room(hit, r, room_ao(p - r.mn, hit.n, r.mx - r.mn));
}

// Wall of room `r` across `axis` at world position `p`; `edge` is the distance to the
// wall's opening, for door frames and window reveals.
fn shade_wall(p: vec3<f32>, rd: vec3<f32>, r: Room, axis: u32, edge: f32) -> vec3<f32> {
    var hit: Hit;
    hit.p = p;
    hit.emit = vec3<f32>(0.0);
    hit.n = select(vec3<f32>(0.0, 0.0, -sign(rd.z)), vec3<f32>(-sign(rd.x), 0.0, 0.0), axis == 0u);

    let local = to_room(p, r);
    let size = room_size(r);
    let is_back = (axis == 0u) == (r.back < 2u) && local.z > size.z - 0.01;
    let u = select(p.x, p.z, axis == 0u);
    hit.albedo = select(wall_albedo(r.h, u, local.y) * 0.95, back_wall(r.h, local.x, local.y, size.x), is_back);
    if edge < 0.07 {
        hit.albedo = WHITE * 0.9;
    }

    return light_room(hit, r, room_ao(p - r.mn, hit.n, r.mx - r.mn));
}

// What a ray sees from the glass at world position `ro` going in direction `rd` (world),
// starting in square `start` of `storey`. It walks through open doors into neighbouring
// rooms, and out of the other windows of corner rooms.
fn trace_rooms(ro_in: vec3<f32>, rd: vec3<f32>, start: vec2<i32>, storey: i32) -> vec3<f32> {
    var ro = ro_in;
    var c = start;
    let inv = safe_inv(rd);
    for (var hop = 0; hop < 4; hop++) {
        let r = room_at(c, storey);
        let tf = max((r.mn - ro) * inv, (r.mx - ro) * inv);
        let t = min(min(tf.x, tf.y), tf.z);
        let p = ro + rd * t;

        if g.look.y > 0.5 {
            let item = nearest_item(ro, rd, r, t);
            if item.y < 50.0 {
                return shade_item(ro, rd, r, u32(item.y), item.x);
            }
        }

        if t == tf.y {
            return shade_slab(p, rd, r);
        }

        let axis = select(1u, 0u, t == tf.x);
        let o = opening(p, axis, storey);
        if o.x < 0.0 && o.y > 0.5 {
            // Out through another window of this room.
            return sky(rd) * 0.8;
        }

        if o.x < 0.0 {
            ro = p;
            c = grid_cell(p + rd * 0.02);
            continue;
        }

        return shade_wall(p, rd, r, axis, o.x);
    }

    return vec3<f32>(0.002);
}

// Interior colour seen through the glass at world position `glass`, view direction `rd_w`.
// `start` is the square behind the window.
fn interior(glass: vec3<f32>, rd_w: vec3<f32>, start: vec2<i32>, storey: i32) -> vec3<f32> {
    if g.mode.x < 0.5 {
        // Interior mapping off: the room's wallpaper as a flat decal on the glass.
        let r = room_at(start, storey);
        var flat_hit: Hit;
        flat_hit.p = glass;
        flat_hit.n = -rd_w;
        flat_hit.albedo = back_wall(r.h, glass.x + glass.z, glass.y - r.mn.y, g.cell.x);
        flat_hit.emit = vec3<f32>(0.0);
        return light_room(flat_hit, r, 1.0);
    }

    return trace_rooms(glass, rd_w, start, storey);
}

// Curtains or blinds hanging just behind the glass. Returns colour (rgb) and coverage (a).
// `h` seeds this window's curtains, `room` is the hash of the room behind it.
fn drapes(ro: vec3<f32>, rd: vec3<f32>, h: u32, room: u32, size: vec3<f32>) -> vec4<f32> {
    if g.look.z < 0.5 || rnd(h, 14u) > 0.6 {
        return vec4<f32>(0.0);
    }

    let p = ro + rd * ((0.12 - ro.z) / rd.z);
    let cloth = mix(fabric(rnd(h, 15u)), WHITE, 0.4);
    let glow = lamp_color(room) * select(0.0, 0.35, lights_on(room)) + sky_ambient() * 0.4;
    let style = u32(rnd(h, 16u) * 3.0);
    var cover = 0.0;
    var shade = 1.0;
    switch style {
        case 0u: {
            // Side drapes with folds.
            let left = size.x * mix(0.08, 0.4, rnd(h, 17u));
            let right = size.x * (1.0 - mix(0.08, 0.4, rnd(h, 18u)));
            cover = select(0.0, 0.93, p.x < left || p.x > right);
            shade = 0.7 + 0.3 * sin(p.x * 28.0);
        }
        case 1u: {
            // Venetian blinds lowered part way, slats tilted.
            let bottom = size.y * mix(0.25, 0.9, rnd(h, 19u));
            cover = select(0.0, 0.92, p.y > bottom && fract(p.y * 11.0) < 0.62);
            shade = 0.8 + 0.2 * fract(p.y * 11.0);
        }
        default: {
            // Roller blind: translucent fabric down to a hem.
            let bottom = size.y * mix(0.35, 0.95, rnd(h, 19u));
            cover = select(0.0, 0.8, p.y > bottom);
        }
    }

    return vec4<f32>(cloth * glow * shade, cover);
}

// Facade

fn sun_light(n: vec3<f32>) -> vec3<f32> {
    return sun_color() * max(dot(n, g.sun.xyz), 0.0) * smoothstep(-0.02, 0.08, g.sun.y);
}

// Precast concrete panels with seams at the storey lines.
fn concrete(local: vec2<f32>, f: vec2<f32>, n: vec3<f32>) -> vec3<f32> {
    let panel = floor(local / vec2<f32>(g.cell.x, g.cell.y));
    let tone = 0.9 + 0.15 * hash2f(panel + 31.0);
    let grain = 0.94 + 0.06 * hash2f(local * 23.0);
    let seam = min(f.y, g.cell.y - f.y);
    var albedo = vec3<f32>(0.52, 0.50, 0.47) * tone * grain * mix(0.6, 1.0, smoothstep(0.0, 0.03, seam));
    // Streaks of grime below each sill.
    let below_sill = SILL_Y - f.y;
    if below_sill > 0.0 && f.x > WIN_X && f.x < g.cell.x - WIN_X {
        albedo *= mix(0.82, 1.0, smoothstep(0.0, 0.8, below_sill));
    }

    // Night: faint warm uplight from the street.
    let uplight = vec3<f32>(1.0, 0.6, 0.3) * 0.06 * exp(-local.y * 0.12) * (1.0 - daylight());
    return albedo * (sun_light(n) + sky_ambient() * 0.75 + uplight);
}

// Window frame and mullions on the glass plane, as coverage in [0, 1].
fn frame_mask(q: vec2<f32>, win: vec2<f32>, h: u32) -> f32 {
    let border = min(min(q.x, win.x - q.x), min(q.y, win.y - q.y));
    var m = 1.0 - smoothstep(0.05, 0.06, border);
    if rnd(h, 24u) < 0.65 {
        m = max(m, 1.0 - smoothstep(0.025, 0.035, abs(q.x - win.x * 0.5)));
    }

    if rnd(h, 25u) < 0.5 {
        m = max(m, 1.0 - smoothstep(0.025, 0.035, abs(q.y - (win.y - 0.55))));
    }

    return m;
}

// Everything seen through one window opening: reveal, frame, glass, room.
fn window(world: vec3<f32>, f: Face, cell: vec2<f32>, fl: vec2<f32>, h: u32) -> vec3<f32> {
    let rd_w = normalize(world - g.eye.xyz);
    let rd = vec3<f32>(dot(rd_w, f.tangent), dot(rd_w, f.bitangent), -dot(rd_w, f.normal));
    let ro = vec3<f32>(fl, 0.0);

    // Step back to the glass plane; if that leaves the opening, the ray hit the reveal.
    let g_pos = ro + rd * (INSET / rd.z);
    let lo = vec2<f32>(WIN_X, SILL_Y);
    let hi = vec2<f32>(g.cell.x - WIN_X, g.cell.y - HEAD_GAP);
    if any(g_pos.xy < lo) || any(g_pos.xy > hi) {
        let reveal_n = select(
            select(-f.tangent, f.tangent, g_pos.x < lo.x),
            select(-f.bitangent, f.bitangent, g_pos.y < lo.y),
            g_pos.x >= lo.x && g_pos.x <= hi.x,
        );
        return vec3<f32>(0.42, 0.40, 0.38) * (sun_light(reveal_n) + sky_ambient() * 0.45);
    }

    let frame_col = vec3<f32>(0.10, 0.10, 0.11) * (sun_light(f.normal) + sky_ambient() * 0.8);
    let frame = frame_mask(g_pos.xy - lo, hi - lo, h);

    // The room behind this window, traced in world space so every window of a room agrees.
    let glass_pos = world + rd_w * (INSET / rd.z);
    let storey = i32(cell.y);
    let start = grid_cell(glass_pos - f.normal * 0.05);
    let interior_col = interior(glass_pos, rd_w, start, storey);
    let room_hash = room_at(start, storey).h;
    let drape = drapes(vec3<f32>(g_pos.xy, 0.0), rd, h, room_hash, vec3<f32>(g.cell.x, g.cell.y, 1.0));
    let room = mix(interior_col, drape.rgb, drape.a);

    let cos_t = abs(rd.z);
    let fresnel = 0.04 + 0.96 * pow(1.0 - cos_t, 5.0);
    let reflectivity = clamp(g.look.x * (0.25 + 0.75 * fresnel), 0.0, 1.0);
    let reflection = sky(reflect(rd_w, f.normal));
    let glass = mix(room * vec3<f32>(0.88, 0.92, 0.94), reflection, reflectivity);

    return mix(glass, frame_col, frame);
}

fn facade(world: vec3<f32>, f: Face) -> vec3<f32> {
    let local = vec2<f32>(dot(world - f.origin, f.tangent), dot(world - f.origin, f.bitangent));
    let cell_size = vec2<f32>(g.cell.x, g.cell.y);
    let cell = floor(local / cell_size);
    let fl = local - cell * cell_size;
    let fi = u32(dot(f.normal, vec3<f32>(1.0, 2.0, 3.0)) + 4.0);
    let h = hash3(i32(cell.x), i32(cell.y), fi * 131u + u32(g.cell.z));

    let opening = fl.x > WIN_X && fl.x < g.cell.x - WIN_X && fl.y > SILL_Y && fl.y < g.cell.y - HEAD_GAP;
    if opening {
        return window(world, f, cell, fl, h);
    }

    // Sill: a lighter ledge under each window.
    let sill = fl.y > SILL_Y - 0.08 && fl.y <= SILL_Y && fl.x > WIN_X - 0.08 && fl.x < g.cell.x - WIN_X + 0.08;
    if sill {
        return vec3<f32>(0.62, 0.61, 0.58) * (sun_light(vec3<f32>(0.0, 1.0, 0.0)) + sky_ambient());
    }

    return concrete(local, fl, f.normal);
}

fn roof(world: vec3<f32>, f: Face) -> vec3<f32> {
    let local = vec2<f32>(dot(world - f.origin, f.tangent), dot(world - f.origin, f.bitangent));
    let edge = min(min(local.x, f.size.x - local.x), min(local.y, f.size.y - local.y));
    let gravel = 0.85 + 0.15 * hash2f(local * 9.0);
    let albedo = select(vec3<f32>(0.30, 0.30, 0.31) * gravel, vec3<f32>(0.55, 0.53, 0.50), edge < 0.4);
    return albedo * (sun_light(f.normal) + sky_ambient());
}

// Distance in metres to the face's outline and its diagonal: the two triangles of the quad.
fn quad_edges(world: vec3<f32>, f: Face) -> f32 {
    let local = vec2<f32>(dot(world - f.origin, f.tangent), dot(world - f.origin, f.bitangent));
    let border = min(min(local.x, f.size.x - local.x), min(local.y, f.size.y - local.y));
    let diagonal = abs(local.x * f.size.y - local.y * f.size.x) / length(f.size);
    return min(border, diagonal);
}

@fragment
fn fs_building(in: BuildingOut) -> @location(0) vec4<f32> {
    let f = face(in.face);
    // Derivatives first, while control flow is still uniform.
    let edge = quad_edges(in.world, f);
    let edge_px = edge / max(fwidth(edge), 1e-4);

    if dot(f.normal, g.eye.xyz - in.world) <= 0.0 {
        discard;
    }

    var col: vec3<f32>;
    if in.face < 4u {
        col = facade(in.world, f);
    } else {
        col = roof(in.world, f);
    }

    let dist = length(in.world - g.eye.xyz);
    col = fog(col, normalize(in.world - g.eye.xyz), dist);
    var out = tonemap(col);
    if g.look.w > 0.5 {
        let line = 1.0 - smoothstep(1.0, 2.0, edge_px);
        out = mix(out, vec3<f32>(0.2, 0.95, 1.0), line);
    }

    return vec4<f32>(out, 1.0);
}
