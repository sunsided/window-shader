// Interior-mapped city block: every facade is one flat quad (two triangles). The rooms behind
// the windows are ray-traced per fragment through a floor plan (see "Floor plan"): procedural
// wallpaper, floors, furniture, doors, curtains and lamps, seeded by integer hashes.
//
// Two pipelines share this module:
//   vs_sky / fs_sky          fullscreen triangle: sky, sun, stars and the ground plaza.
//   vs_building / fs_building five quads per building (four facades and the roof), one
//                             instance per building.
//
// The building pass works in the building's own frame: world space shifted so the footprint
// is centred on the origin (see `eye` and `B`).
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
    // x: cell width, y: upper storey height, z: time of day in [0, 1), w: fraction of rooms
    // with someone at home.
    cell: vec4<f32>,
    // x: glass reflectivity, y: furniture on, z: curtains on, w: wireframe overlay on.
    look: vec4<f32>,
    // x: interior (0 flat decal, 1 traced, 2 cubemap atlas). y: fraction of walls with doors.
    // z: number of buildings. w: lights follow the clock.
    mode: vec4<f32>,
    // x: people on.
    extra: vec4<f32>,
    buildings: array<Building, 9>,
}

struct Building {
    // xy: footprint centre (world x, z). zw: half width (x) and half depth (z), metres.
    place: vec4<f32>,
    // x: height (metres), y: seed, z: window style (see "Window shapes"), w: open-plan fraction.
    shape: vec4<f32>,
    // x: ground storey height (metres), y: shops on the ground floor, z: balcony fraction.
    floors: vec4<f32>,
}

@group(0) @binding(0) var<uniform> g: Globals;

// The building being drawn, copied from `g.buildings` at the start of each building shader.
var<private> B: Building;

fn building_count() -> u32 {
    return min(u32(g.mode.z + 0.5), 9u);
}

// Half width and half depth of the footprint.
fn half_size() -> vec2<f32> {
    return B.place.zw;
}

fn height() -> f32 {
    return B.shape.x;
}

fn style() -> u32 {
    return u32(B.shape.z + 0.5);
}

// The building's frame: world space shifted so the footprint is centred on the origin.
fn origin() -> vec3<f32> {
    return vec3<f32>(B.place.x, 0.0, B.place.y);
}

// The viewer in the building's frame: the camera, or the centre of the room being baked into
// the atlas. Set by each entry point that needs it (`set_building`, `fs_bake`).
var<private> EYE: vec3<f32>;

fn eye() -> vec3<f32> {
    return EYE;
}

// True while baking the atlas, whose rooms leave out the residents: a cubemap seen from the
// room's centre would flatten anyone near it into a giant on the wall.
var<private> BAKING: bool;

// Make building `i` the one being drawn, seen from the camera.
fn set_building(i: u32) {
    B = g.buildings[min(i, 8u)];
    EYE = g.eye.xyz - origin();
}

// Cubemap atlas (interior mode 2): ATLAS_ROOMS baked rooms in rows, six cube faces of
// ATLAS_TILE texels each across; colours stored divided by ATLAS_SCALE.
@group(1) @binding(0) var atlas: texture_2d<f32>;
@group(1) @binding(1) var atlas_sampler: sampler;

// Brick facade material (style 4), repeating every BRICK_TILE metres.
@group(1) @binding(2) var bricks: texture_2d<f32>;
@group(1) @binding(3) var brick_sampler: sampler;

const BRICK_TILE: f32 = 2.43;

// Screen-space derivatives of the fragment's position in the building's frame, taken while
// control flow is uniform so textures can be filtered from deep inside the shading.
var<private> DPDX: vec3<f32>;
var<private> DPDY: vec3<f32>;

const ATLAS_ROOMS: u32 = 16u;
const ATLAS_TILE: f32 = 128.0;
const ATLAS_SCALE: f32 = 4.0;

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

// Paved plaza around the buildings, with their sun shadows and contact darkening.
fn ground(p: vec3<f32>) -> vec3<f32> {
    let tile = floor(p.xz / 1.5);
    let f = fract(p.xz / 1.5);
    let grout = step(0.04, f.x) * step(0.04, f.y);
    let shade = 0.85 + 0.3 * hash2f(tile);
    var albedo = vec3<f32>(0.30, 0.29, 0.28) * shade * mix(0.55, 1.0, grout);

    // Sun shadow: is a building between this point and the sun? Contact darkening: how
    // close is the nearest wall?
    let sd = g.sun.xyz;
    let inv = safe_inv(sd);
    var lit = 1.0;
    var edge = 1e3;
    for (var i = 0u; i < building_count(); i++) {
        let b = g.buildings[i];
        let c = vec3<f32>(b.place.x, 0.0, b.place.y);
        let e = vec3<f32>(b.place.z, b.shape.x, b.place.w);
        let hit = ray_box(p + vec3<f32>(0.0, 0.01, 0.0), inv, c - vec3<f32>(e.x, 0.0, e.z), c + e);
        if hit.x < hit.y && hit.y > 0.0 {
            lit = 0.0;
        }

        let q = abs(p.xz - b.place.xy) - b.place.zw;
        edge = min(edge, length(max(q, vec2<f32>(0.0))) + min(max(q.x, q.y), 0.0));
    }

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
    let hw = half_size().x;
    let hd = half_size().y;
    let h = height();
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
    // Position in the building's frame.
    @location(0) local: vec3<f32>,
    @location(1) @interpolate(flat) face: u32,
    @location(2) @interpolate(flat) building: u32,
}

@vertex
fn vs_building(@builtin(vertex_index) i: u32, @builtin(instance_index) bi: u32) -> BuildingOut {
    set_building(bi);
    let corners = array<vec2<f32>, 6>(
        vec2<f32>(0.0, 0.0), vec2<f32>(1.0, 0.0), vec2<f32>(1.0, 1.0),
        vec2<f32>(0.0, 0.0), vec2<f32>(1.0, 1.0), vec2<f32>(0.0, 1.0),
    );
    let fi = i / 6u;
    let f = face(fi);
    let c = corners[i % 6u] * f.size;
    let local = f.origin + f.tangent * c.x + f.bitangent * c.y;

    var out: BuildingOut;
    out.clip = g.view_proj * vec4<f32>(local + origin(), 1.0);
    out.local = local;
    out.face = fi;
    out.building = bi;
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
// 0 living room, 1 bedroom, 2 office, 3 kitchen, 4 TV lounge, 5 shop.
fn furniture(h: u32, kind: u32, k: u32, size: vec3<f32>) -> Item {
    let w = size.x;
    let d = size.z;
    let cx = w * mix(0.38, 0.62, rnd(h, 20u));
    let cloth = fabric(rnd(h, 21u));
    let accent = fabric(rnd(h, 22u));

    switch kind {
        case 0u: {
            switch k {
                case 0u: { return item(cx - 1.0, cx + 1.0, 0.0, 0.45, d - 0.95, d - 0.05, cloth, 0u); }
                case 1u: { return item(cx - 1.0, cx + 1.0, 0.0, 0.88, d - 0.30, d - 0.05, cloth * 0.85, 0u); }
                case 2u: { return item(cx - 0.55, cx + 0.55, 0.0, 0.40, d - 2.0, d - 1.45, WOOD, 0u); }
                default: { return item(cx + 1.1, cx + 1.55, 0.0, 0.55, d - 0.55, d - 0.1, WOOD * 0.8, 0u); }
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
        case 5u: {
            // Shop: shelves of goods along the back wall and one side, a counter, and a
            // display table behind the window.
            let fit = vec3<f32>(0.72, 0.74, 0.76);
            switch k {
                case 0u: { return item(0.05, w - 0.05, 0.0, 2.3, d - 0.45, d - 0.05, fit, 5u); }
                case 1u: { return item(0.05, 0.5, 0.0, 1.9, 1.2, d - 1.0, fit, 5u); }
                case 2u: { return item(cx - 0.8, cx + 0.8, 0.0, 0.75, 0.8, 1.7, WOOD, 5u); }
                default: { return item(w * 0.62, w * 0.62 + 1.5, 0.0, 1.0, d - 2.2, d - 1.6, cloth, 0u); }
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

// Hour of the day, 0 to 24.
fn hour() -> f32 {
    return g.cell.z * 24.0;
}

// Whether the lamp of a flat seeded with `h` is on. Someone is at home in a share of the
// flats (the panel's "lights on"). With the clock on, each of them also has their own
// evening: lamps go on once it is dark enough for that tenant and off at their bedtime,
// some after midnight, and on again for early risers before sunrise.
fn lights_on(h: u32) -> bool {
    let home = rnd(h, 2u) < g.cell.w;
    if g.mode.w < 0.5 {
        return home;
    }

    let wake = mix(5.0, 7.5, rnd(h, 33u));
    let sleep = mix(21.5, 25.5, rnd(h, 34u));
    let t = hour();
    let awake = (t >= wake && t < sleep) || t + 24.0 < sleep;
    let dark = daylight() < mix(0.2, 0.8, rnd(h, 32u));
    return home && awake && dark;
}

// Whether a shop seeded with `h` is lit: during opening hours (08:00 to 20:00), and for
// half of them a lit display window until late. One in eight stands empty.
fn shop_lit(h: u32) -> bool {
    if rnd(h, 36u) < 0.125 {
        return false;
    }

    if g.mode.w < 0.5 {
        return rnd(h, 2u) < g.cell.w;
    }

    let t = hour();
    return (t >= 8.0 && t < 20.0) || (t >= 20.0 && t < 23.5 && rnd(h, 35u) < 0.5);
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

// Where wall `wall` (0..3) of a room hangs a picture, if it does: centre along the wall
// from the room's corner and height (xy), half size (zw); zw is zero for a bare wall.
// About a third of the walls get one.
fn picture_place(h: u32, wall: u32, len: f32) -> vec4<f32> {
    let k = pcg(h ^ ((wall + 1u) * 0x85EBCA6Bu));
    let half = vec2<f32>(mix(0.18, 0.5, rnd(k, 1u)), mix(0.15, 0.38, rnd(k, 2u)));
    if rnd(k, 0u) > 0.35 || len < half.x * 2.0 + 0.8 {
        return vec4<f32>(0.0);
    }

    let c = vec2<f32>(mix(half.x + 0.4, len - half.x - 0.4, rnd(k, 3u)), mix(1.45, 1.7, rnd(k, 4u)));
    return vec4<f32>(c, half);
}

// The picture's colour at `q` (metres from its centre), for a picture of half size `half`
// seeded by `k`: frame, optional mount, then an abstract, a landscape or colour blocks.
fn picture_color(k: u32, q: vec2<f32>, half: vec2<f32>) -> vec3<f32> {
    let d = abs(q) - half;
    let e = max(d.x, d.y);
    let frame_w = mix(0.025, 0.06, rnd(k, 5u));
    if e > -frame_w {
        let frames = array<vec3<f32>, 4>(DARK, WOOD, vec3<f32>(0.75, 0.58, 0.25), WHITE);
        return frames[min(u32(rnd(k, 6u) * 4.0), 3u)];
    }

    if rnd(k, 7u) < 0.5 && e > -frame_w - 0.05 {
        return WHITE * 1.05;
    }

    let uv = q / half;
    switch min(u32(rnd(k, 8u) * 3.0), 2u) {
        case 0u: {
            return mix(palette(rnd(k, 9u)), fabric(rnd(k, 10u)), smoothstep(-0.6, 0.6, uv.x + uv.y * 0.8));
        }
        case 1u: {
            // Landscape: sky over two rows of hills.
            let sky_col = mix(vec3<f32>(0.95, 0.6, 0.35), vec3<f32>(0.45, 0.65, 0.9), smoothstep(-0.2, 1.0, uv.y));
            let far = 0.1 * sin(uv.x * 4.0 + rnd(k, 11u) * 6.0) - 0.1;
            let near = 0.15 * sin(uv.x * 2.5 + rnd(k, 12u) * 6.0) - 0.45;
            let hills = select(sky_col, vec3<f32>(0.30, 0.45, 0.35), uv.y < far);
            return select(hills, vec3<f32>(0.18, 0.30, 0.20), uv.y < near);
        }
        default: {
            // Colour blocks between black bars.
            let cell = floor(uv * vec2<f32>(1.6, 1.3) + rnd(k, 13u));
            let f = fract(uv * vec2<f32>(1.6, 1.3) + rnd(k, 13u));
            let bar = min(min(f.x, 1.0 - f.x), min(f.y, 1.0 - f.y)) < 0.04;
            let tint = hash2f(cell + f32(k & 255u));
            let block = select(WHITE, fabric(tint), tint > 0.55);
            return select(block, DARK, bar);
        }
    }
}

// A rug on the floor of room `r` at world position `p`, in about 40 % of rooms: colour and
// coverage. Bordered, striped or diamond-patterned.
fn rug(r: Room, p: vec3<f32>) -> vec4<f32> {
    if rnd(r.h, 45u) > 0.4 {
        return vec4<f32>(0.0);
    }

    let q = to_room(p, r).xz;
    let size = room_size(r).xz;
    let c = size * vec2<f32>(mix(0.4, 0.6, rnd(r.h, 46u)), mix(0.45, 0.6, rnd(r.h, 47u)));
    let half = vec2<f32>(min(mix(0.8, 1.4, rnd(r.h, 48u)), size.x * 0.4), min(mix(0.6, 1.1, rnd(r.h, 49u)), size.y * 0.35));
    let d = abs(q - c) - half;
    let e = max(d.x, d.y);
    if e > 0.0 {
        return vec4<f32>(0.0);
    }

    let base = fabric(rnd(r.h, 50u));
    let trim = mix(palette(rnd(r.h, 51u)), WHITE, 0.3);
    var col = base;
    switch min(u32(rnd(r.h, 52u) * 3.0), 2u) {
        case 0u: { col = select(base, base * 0.7, fract((q.x - c.x) * 3.0) < 0.5); }
        case 1u: { col = select(base, trim * 0.8, fract((abs(q.x - c.x) + abs(q.y - c.y)) * 2.5) < 0.2); }
        default: {}
    }

    col = select(col, trim, e > -0.14 && e < -0.07);
    return vec4<f32>(col * (0.9 + 0.1 * hash2f(q * 60.0)), 1.0);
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
        case 4u: {
            // Bed: duvet with a folded top band.
            hit.albedo = select(it.col, fabric(rnd(h, 23u)), p.z < it.mn.z + 1.2);
        }
        case 5u: {
            // Goods: rows of brightly packed products on every face, with shelf boards.
            let row = floor(p.y / 0.38);
            let slot = floor((p.x + p.z) / 0.16);
            let tone = hash2f(vec2<f32>(row, slot) + f32(h & 63u));
            let goods = mix(palette(tone), fabric(fract(tone * 7.3)), step(0.5, fract(tone * 3.1))) * 1.2;
            let board = fract(p.y / 0.38) < 0.08;
            let on_top = n.y > 0.5;
            hit.albedo = select(select(goods, it.col * 0.8, board), it.col, on_top && it.mx.y > 1.0);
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

// Potted plants
//
// About 30 % of rooms, and every living room, get a plant by a window corner: a ray-traced
// cylinder pot with soil, and foliage made of overlapping leaf balls (spheres), all in the
// room's furniture space.

const POT_R: f32 = 0.16;
const POT_H: f32 = 0.38;

// Where a room's plant stands, if it has one.
struct Plant {
    // Pot centre on the floor (furniture-space x and z).
    base: vec2<f32>,
    // Horizontal reach of the foliage from the stem, in metres.
    spread: f32,
    // Height of the top of the foliage, in metres.
    top: f32,
    present: bool,
}

fn plant_spec(h: u32, kind: u32, size: vec3<f32>) -> Plant {
    var pl: Plant;
    pl.present = kind == 0u || (kind != 5u && rnd(h, 40u) < 0.3);
    pl.base = vec2<f32>(select(size.x - 0.5, 0.5, rnd(h, 41u) < 0.5), mix(0.5, 0.75, rnd(h, 42u)));
    pl.spread = mix(0.22, 0.38, rnd(h, 44u));
    pl.top = mix(1.0, 1.6, rnd(h, 46u));
    return pl;
}

// Leaf ball `i` (0..6): centre (xyz) and radius (w). Ball 0 sits low on the stem, the
// others spiral around it up to the top.
fn plant_ball(pl: Plant, h: u32, i: u32) -> vec4<f32> {
    let angle = f32(i) * 2.4 + rnd(h, 60u + i) * 1.2;
    let reach = pl.spread * select(mix(0.35, 0.8, rnd(h, 70u + i)), 0.1, i == 0u);
    let r = mix(0.13, 0.2, rnd(h, 90u + i)) * pl.spread / 0.3;
    let y = select(mix(POT_H + 0.3, pl.top - r, f32(i - 1u) / 5.0 + rnd(h, 80u + i) * 0.1), POT_H + r * 0.7, i == 0u);
    return vec4<f32>(pl.base.x + cos(angle) * reach, y, pl.base.y + sin(angle) * reach, r);
}

// Entry distance of a unit ray into sphere `s` (centre xyz, radius w), or 1e9.
fn ray_sphere(ro: vec3<f32>, rd: vec3<f32>, s: vec4<f32>) -> f32 {
    let oc = ro - s.xyz;
    let b = dot(oc, rd);
    let disc = b * b - (dot(oc, oc) - s.w * s.w);
    if disc < 0.0 {
        return 1e9;
    }

    let t = -b - sqrt(disc);
    return select(1e9, t, t > 0.0);
}

// Entry distance into the pot: its round side or the soil on top, or 1e9.
fn ray_pot(ro: vec3<f32>, rd: vec3<f32>, pl: Plant) -> f32 {
    var t = 1e9;
    let o = ro.xz - pl.base;
    let a = dot(rd.xz, rd.xz);
    let b = dot(o, rd.xz);
    let disc = b * b - a * (dot(o, o) - POT_R * POT_R);
    if disc > 0.0 && a > 1e-6 {
        let t0 = (-b - sqrt(disc)) / a;
        let y = ro.y + rd.y * t0;
        if t0 > 0.0 && y > 0.0 && y < POT_H {
            t = t0;
        }
    }

    if rd.y < 0.0 {
        let tc = (POT_H - ro.y) / rd.y;
        let q = ro.xz + rd.xz * tc - pl.base;
        if tc > 0.0 && tc < t && dot(q, q) < POT_R * POT_R {
            t = tc;
        }
    }

    return t;
}

// Nearest hit on the room's plant, as (t, part): part 4 is the pot, 5 + i leaf ball i.
fn plant_hit(ro: vec3<f32>, rd: vec3<f32>, h: u32, kind: u32, size: vec3<f32>) -> vec2<f32> {
    let pl = plant_spec(h, kind, size);
    if !pl.present {
        return vec2<f32>(1e9, 99.0);
    }

    var best = vec2<f32>(ray_pot(ro, rd, pl), 4.0);
    for (var i = 0u; i < 6u; i++) {
        let t = ray_sphere(ro, rd, plant_ball(pl, h, i));
        if t < best.x {
            best = vec2<f32>(t, 5.0 + f32(i));
        }
    }

    return best;
}

// Surface of plant part `k` (see `plant_hit`) at furniture-space point `p`. The leaf balls
// are split into leaf-sized patches of varying green with darker edges, and shade darker
// underneath, as if the upper leaves shadow the lower ones.
fn shade_plant(p: vec3<f32>, h: u32, kind: u32, size: vec3<f32>, k: u32) -> Hit {
    let pl = plant_spec(h, kind, size);
    var hit: Hit;
    hit.p = p;
    hit.emit = vec3<f32>(0.0);
    if k == 4u {
        let on_soil = p.y > POT_H - 1e-3;
        hit.n = select(normalize(vec3<f32>(p.x - pl.base.x, 0.0, p.z - pl.base.y)), vec3<f32>(0.0, 1.0, 0.0), on_soil);
        let pot = select(vec3<f32>(0.55, 0.30, 0.20), WHITE, rnd(h, 43u) < 0.4);
        hit.albedo = select(pot * select(1.0, 0.75, p.y > POT_H - 0.05), vec3<f32>(0.10, 0.07, 0.05), on_soil);
        return hit;
    }

    let ball = plant_ball(pl, h, k - 5u);
    hit.n = normalize(p - ball.xyz);
    let q = hit.n * 5.0 + f32(k);
    let cell = vec3<i32>(floor(q));
    let f = fract(q);
    let tone = rnd(hash3(cell.x, cell.y, u32(cell.z + 99)), 0u);
    let edge = min(min(f.x, 1.0 - f.x), min(f.y, 1.0 - f.y));
    let green = mix(vec3<f32>(0.10, 0.30, 0.09), vec3<f32>(0.32, 0.50, 0.14), tone);
    let under = mix(0.45, 1.0, hit.n.y * 0.5 + 0.5);
    hit.albedo = green * mix(0.6, 1.0, smoothstep(0.0, 0.12, edge)) * under;
    return hit;
}

// People
//
// In some lit rooms a resident stands or walks to and fro: one flat silhouette card per room
// in furniture space, turned to face the eye, built from a head disc and capsules for the
// torso, arms and legs.

// Card of the room's resident at time `time`: centre on the floor (xz) and stride phase (w,
// 0 when standing), or `present` false.
struct Person {
    at: vec3<f32>,
    stride: f32,
    present: bool,
}

fn person(h: u32, kind: u32, size: vec3<f32>, lit: bool) -> Person {
    var pe: Person;
    pe.present = !BAKING && g.extra.x > 0.5 && lit && rnd(h, 110u) < 0.55 && size.x > 1.6;
    let lo = 0.5;
    let hi = size.x - 0.5;
    let z = mix(1.0, max(size.z - 1.4, 1.2), rnd(h, 111u));
    var x = mix(lo, hi, rnd(h, 112u));
    pe.stride = 0.0;
    if rnd(h, 113u) < 0.5 {
        // Walking: a triangle wave between the side walls at about 0.6 m/s.
        let span = hi - lo;
        let phase = g.eye.w * 0.6 / (2.0 * span) + rnd(h, 114u);
        x = lo + span * (1.0 - abs(fract(phase) * 2.0 - 1.0));
        pe.stride = sin(g.eye.w * 6.0 + rnd(h, 115u) * 6.0);
    }

    pe.at = vec3<f32>(x, 0.0, z);
    return pe;
}

// Distance from `q` to the segment from `a` to `b`, minus `r`.
fn capsule(q: vec2<f32>, a: vec2<f32>, b: vec2<f32>, r: f32) -> f32 {
    let pa = q - a;
    let ba = b - a;
    let t = clamp(dot(pa, ba) / dot(ba, ba), 0.0, 1.0);
    return length(pa - ba * t) - r;
}

// Signed distance to the silhouette at card coordinates `q` (x across, y up, metres), with
// the legs and arms swinging by `stride` in [-1, 1].
fn person_dist(q: vec2<f32>, stride: f32) -> f32 {
    let swing = stride * 0.16;
    let head = length(q - vec2<f32>(0.0, 1.62)) - 0.11;
    let torso = capsule(q, vec2<f32>(0.0, 0.95), vec2<f32>(0.0, 1.36), 0.17);
    let neck = capsule(q, vec2<f32>(0.0, 1.36), vec2<f32>(0.0, 1.52), 0.05);
    let legs = min(
        capsule(q, vec2<f32>(-0.08, 0.9), vec2<f32>(-0.1 + swing, 0.05), 0.065),
        capsule(q, vec2<f32>(0.08, 0.9), vec2<f32>(0.1 - swing, 0.05), 0.065),
    );
    let arms = min(
        capsule(q, vec2<f32>(-0.2, 1.38), vec2<f32>(-0.25 - swing * 0.6, 0.9), 0.045),
        capsule(q, vec2<f32>(0.2, 1.38), vec2<f32>(0.25 + swing * 0.6, 0.9), 0.045),
    );
    return min(min(head, neck), min(min(torso, legs), arms));
}

// Horizontal unit normal of the card at `pe`, facing `eye_l` (furniture space).
fn card_normal(pe: Person, eye_l: vec3<f32>) -> vec3<f32> {
    let d = eye_l.xz - pe.at.xz;
    let n = d / max(length(d), 1e-3);
    return vec3<f32>(n.x, 0.0, n.y);
}

// Distance along the furniture-space ray to the resident's silhouette, or 1e9.
fn person_hit(ro: vec3<f32>, rd: vec3<f32>, pe: Person, eye_l: vec3<f32>) -> f32 {
    if !pe.present {
        return 1e9;
    }

    let n = card_normal(pe, eye_l);
    let denom = dot(rd, n);
    if abs(denom) < 1e-4 {
        return 1e9;
    }

    let t = dot(pe.at - ro, n) / denom;
    let p = ro + rd * t;
    let across = vec3<f32>(-n.z, 0.0, n.x);
    let q = vec2<f32>(dot(p - pe.at, across), p.y);
    return select(1e9, t, t > 0.0 && person_dist(q, pe.stride) < 0.0);
}

// The resident's surface at furniture-space point `p`: skin, hair, top and trousers.
fn shade_person(p: vec3<f32>, h: u32, pe: Person, eye_l: vec3<f32>) -> Hit {
    var hit: Hit;
    hit.p = p;
    hit.emit = vec3<f32>(0.0);
    hit.n = card_normal(pe, eye_l);
    let skins = array<vec3<f32>, 4>(
        vec3<f32>(0.80, 0.60, 0.48),
        vec3<f32>(0.62, 0.42, 0.30),
        vec3<f32>(0.42, 0.28, 0.20),
        vec3<f32>(0.88, 0.70, 0.58),
    );
    let skin = skins[min(u32(rnd(h, 116u) * 4.0), 3u)];
    let top = fabric(rnd(h, 117u)) * 1.1;
    let trousers = mix(fabric(rnd(h, 118u)), DARK, 0.5);
    let hair = mix(DARK, vec3<f32>(0.45, 0.30, 0.15), rnd(h, 119u));
    if p.y > 1.66 {
        hit.albedo = hair;
    } else if p.y > 1.45 {
        hit.albedo = skin;
    } else if p.y > 0.92 {
        let across = abs(dot(p - pe.at, vec3<f32>(-hit.n.z, 0.0, hit.n.x)));
        hit.albedo = select(top, skin, across > 0.22 && p.y < 1.05);
    } else {
        hit.albedo = trousers;
    }

    return hit;
}

// Window shapes
//
// The building's style (`style()`) picks the windows: 0 modern (wide rectangles), 1 Altbau
// (tall casements with a T or + shaped frame), 2 arched (round tops with fan glazing), 3
// Gruenderzeit (Altbau with arched ground and top floors). Shops on the ground floor get
// shopfronts (4) whatever the style. One signed distance function per shape serves the
// facade cut-out, the reveal, the frames, the view out from inside and the sun patches.

// A window opening in cell space (x from the cell's left edge, y from the storey floor).
struct Shape {
    lo: vec2<f32>,
    // Upper right corner; for an arched window the apex of the arch.
    hi: vec2<f32>,
    // Round top: a half circle spanning [lo.x, hi.x] that peaks at hi.y.
    arch: bool,
    // 0 modern, 1 Altbau, 2 arched, 4 shopfront.
    style: u32,
}

// Storeys
//
// The ground storey may be taller than the others (shops, historic buildings); every other
// storey is g.cell.y high.

fn ground_height() -> f32 {
    return B.floors.x;
}

fn storeys() -> i32 {
    return 1 + i32(round((height() - ground_height()) / g.cell.y));
}

// Height of the floor of `storey` above the ground.
fn storey_base(storey: i32) -> f32 {
    if storey <= 0 {
        return 0.0;
    }

    return ground_height() + f32(storey - 1) * g.cell.y;
}

fn storey_height(storey: i32) -> f32 {
    return select(g.cell.y, ground_height(), storey == 0);
}

// The storey at height `y` above the ground.
fn storey_at(y: f32) -> i32 {
    if y < ground_height() {
        return 0;
    }

    return 1 + i32(floor((y - ground_height()) / g.cell.y));
}

fn is_shop(storey: i32) -> bool {
    return B.floors.y > 0.5 && storey == 0;
}

// The window shape of `storey`.
fn window_shape(storey: i32) -> Shape {
    var st = style();
    if st == 4u {
        // Brick buildings take Altbau windows.
        st = 1u;
    }

    if st == 3u {
        st = select(1u, 2u, storey == 0 || storey == storeys() - 1);
    }

    if is_shop(storey) {
        st = 4u;
    }

    let cx = g.cell.x * 0.5;
    let top = storey_height(storey);
    var s: Shape;
    s.style = st;
    s.arch = st == 2u;
    switch st {
        case 0u: {
            s.lo = vec2<f32>(WIN_X, SILL_Y);
            s.hi = vec2<f32>(g.cell.x - WIN_X, top - HEAD_GAP);
        }
        case 1u: {
            s.lo = vec2<f32>(cx - 0.62, 0.7);
            s.hi = vec2<f32>(cx + 0.62, top - 0.45);
        }
        case 4u: {
            // Shopfront: nearly the whole bay, under a fascia for the sign.
            s.lo = vec2<f32>(0.3, 0.3);
            s.hi = vec2<f32>(g.cell.x - 0.3, top - 1.05);
        }
        default: {
            s.lo = vec2<f32>(cx - 0.62, 0.7);
            s.hi = vec2<f32>(cx + 0.62, top - 0.32);
        }
    }

    return s;
}

// Height where the arch starts; the top edge for a rectangular window.
fn spring(s: Shape) -> f32 {
    return select(s.hi.y, s.hi.y - (s.hi.x - s.lo.x) * 0.5, s.arch);
}

// Signed distance from `q` (cell space) to the window's outline; negative inside.
fn window_dist(q: vec2<f32>, s: Shape) -> f32 {
    let sp = spring(s);
    let body = rect_dist(q, s.lo, vec2<f32>(s.hi.x, sp));
    if !s.arch {
        return body;
    }

    let c = vec2<f32>((s.lo.x + s.hi.x) * 0.5, sp);
    let dome = max(length(q - c) - (s.hi.x - s.lo.x) * 0.5, sp - q.y);
    return min(body, dome);
}

// Direction into the opening at `q`, in cell space: the reveal's normal.
fn window_inward(q: vec2<f32>, s: Shape) -> vec2<f32> {
    let e = 0.005;
    let grad = vec2<f32>(
        window_dist(q + vec2<f32>(e, 0.0), s) - window_dist(q - vec2<f32>(e, 0.0), s),
        window_dist(q + vec2<f32>(0.0, e), s) - window_dist(q - vec2<f32>(0.0, e), s),
    );
    return -normalize(grad + vec2<f32>(1e-6, 0.0));
}

// Coverage of a glazing bar at distance `d` from its centre line, `w` its half width.
fn bar(d: f32, w: f32) -> f32 {
    return 1.0 - smoothstep(w - 0.008, w, abs(d));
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
    storey: i32,
}

fn seed() -> u32 {
    return u32(B.shape.y);
}

// Furniture layout of room `r` (see `furniture`).
fn room_kind(r: Room) -> u32 {
    if is_shop(r.storey) {
        return 5u;
    }

    return u32(rnd(r.h, 1u) * 5.0);
}

// Whether room `r` has its lights on.
fn room_lit(r: Room) -> bool {
    if is_shop(r.storey) {
        return shop_lit(r.h);
    }

    return lights_on(r.h);
}

// Squares along x and z.
fn grid_size() -> vec2<i32> {
    return max(vec2<i32>(round(half_size() * 2.0 / g.cell.x)), vec2<i32>(1));
}

// The square under world position `p`.
fn grid_cell(p: vec3<f32>) -> vec2<i32> {
    let c = vec2<i32>(floor((p.xz + half_size()) / g.cell.x));
    return clamp(c, vec2<i32>(0), grid_size() - 1);
}

// The room that contains square `c` on `storey`.
fn room_at(c: vec2<i32>, storey: i32) -> Room {
    let n = grid_size();
    let block = c / 2;
    let bh = hash3(block.x, block.y, u32(storey) * 7919u + seed());
    var merge = 0u;
    if rnd(bh, 0u) < B.shape.w {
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
    let hs = half_size();
    let fy = storey_base(storey);
    var r: Room;
    r.mn = vec3<f32>(f32(lo.x) * cw - hs.x, fy, f32(lo.y) * cw - hs.y);
    r.mx = vec3<f32>(f32(hi.x) * cw - hs.x, fy + storey_height(storey), f32(hi.y) * cw - hs.y);
    r.h = hash3(lo.x, lo.y, u32(storey) * 104729u + seed() * 31u + 5u);
    r.storey = storey;

    let centre = (r.mn.xz + r.mx.xz) * 0.5 / hs;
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
    let hs = half_size();
    let along = select(p.x + hs.x, p.z + hs.y, axis == 0u);
    let across = select(p.z + hs.y, p.x + hs.x, axis == 0u);
    let n = grid_size();
    let line = i32(round(across / g.cell.x));
    let seg = i32(floor(along / g.cell.x));
    let q = vec2<f32>(along - f32(seg) * g.cell.x, p.y - storey_base(storey));

    if line <= 0 || line >= select(n.y, n.x, axis == 0u) {
        return vec2<f32>(window_dist(q, window_shape(storey)), 1.0);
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

    let w = opening(o + s * t, select(1u, 0u, t == tf.x), r.storey);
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
    let on = select(0.0, select(1.0, 1.6, is_shop(r.storey)), room_lit(r));
    // Bigger rooms get a brighter lamp, so open-plan rooms stay lit at the far end.
    let area = (r.mx.x - r.mn.x) * (r.mx.z - r.mn.z);
    let falloff = 0.3 * min(1.0, 13.0 / area);
    let lamp_light = lamp_color(r.h) * on * (ndl * 0.8 + 0.2) * 1.5 / (1.0 + dist2 * falloff);

    // Daylight through the windows, weaker the further from the facade.
    let from_facade = min(half_size().x - abs(hit.p.x), half_size().y - abs(hit.p.z));
    let fade = mix(1.0, 0.25, clamp(from_facade / 6.0, 0.0, 1.0));
    let window_light = mix(sky_ambient(), vec3<f32>(dot(sky_ambient(), vec3<f32>(0.333))), 0.6) * 1.1 * fade;

    let sun = sun_patch(hit.p, hit.n, r);

    return hit.albedo * ((lamp_light + window_light + vec3<f32>(0.004)) * ao + sun) + hit.emit;
}

// Nearest furniture of room `r` along the ray closer than `t_max`, as (t, index): 0..4 the
// layout's boxes, 4 the plant's pot, 5 and up its leaf balls, 20 the resident, 99 none. The ray is in world space; furniture lives in the room's furniture space.
fn nearest_item(ro: vec3<f32>, rd: vec3<f32>, r: Room, t_max: f32) -> vec2<f32> {
    let ro_l = to_room(ro, r);
    let rd_l = dir_to_room(rd, r.back);
    let inv = safe_inv(rd_l);
    let size = room_size(r);
    let kind = room_kind(r);
    var best = vec2<f32>(t_max, 99.0);
    for (var k = 0u; k < 4u; k++) {
        let it = furniture(r.h, kind, k, size);
        let t = ray_box(ro_l, inv, it.mn, it.mx);
        if t.x < t.y && t.x > 0.0 && t.x < best.x {
            best = vec2<f32>(t.x, f32(k));
        }
    }

    let plant = plant_hit(ro_l, rd_l, r.h, kind, size);
    if plant.x < best.x {
        best = plant;
    }

    let pe = person(r.h, kind, size, room_lit(r));
    let tp = person_hit(ro_l, rd_l, pe, to_room(eye(), r));
    if tp < best.x {
        best = vec2<f32>(tp, 20.0);
    }

    return best;
}

// Shade furniture piece `k` of room `r` where the world ray meets it at `t`.
fn shade_item(ro: vec3<f32>, rd: vec3<f32>, r: Room, k: u32, t: f32) -> vec3<f32> {
    if k == 20u {
        let pe = person(r.h, room_kind(r), room_size(r), room_lit(r));
        var body = shade_person(to_room(ro, r) + dir_to_room(rd, r.back) * t, r.h, pe, to_room(eye(), r));
        body.p = ro + rd * t;
        body.n = dir_from_room(body.n, r.back);
        return light_room(body, r, 1.0);
    }

    if k >= 4u {
        var plant = shade_plant(to_room(ro, r) + dir_to_room(rd, r.back) * t, r.h, room_kind(r), room_size(r), k);
        plant.p = ro + rd * t;
        plant.n = dir_from_room(plant.n, r.back);
        return light_room(plant, r, 1.0);
    }

    let it = furniture(r.h, room_kind(r), k, room_size(r));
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
        let carpet = rug(r, p);
        hit.albedo = mix(floor_albedo(r.h, p), carpet.rgb, carpet.a);
    } else {
        hit.n = vec3<f32>(0.0, -1.0, 0.0);
        hit.albedo = vec3<f32>(0.82, 0.81, 0.78);
        let lamp = length(p.xz - (r.mn.xz + r.mx.xz) * 0.5);
        if room_lit(r) && lamp < 0.28 {
            hit.emit = lamp_color(r.h) * 4.0;
        }
    }

    return light_room(hit, r, room_ao(p - r.mn, hit.n, r.mx - r.mn));
}

// Wall of room `r` across `axis` at world position `p`; `edge` is the distance to the
// wall's opening, for door frames and window reveals. Interior walls may hang a picture.
fn shade_wall(p: vec3<f32>, rd: vec3<f32>, r: Room, axis: u32, edge: f32, outer: bool) -> vec3<f32> {
    var hit: Hit;
    hit.p = p;
    hit.emit = vec3<f32>(0.0);
    hit.n = select(vec3<f32>(0.0, 0.0, -sign(rd.z)), vec3<f32>(-sign(rd.x), 0.0, 0.0), axis == 0u);

    let u = select(p.x - r.mn.x, p.z - r.mn.z, axis == 0u);
    let y = p.y - r.mn.y;
    hit.albedo = wall_albedo(r.h, u, y) * 0.95;
    if !outer {
        hit.albedo = hang_picture(hit.albedo, p, r, axis, u, y);
    }

    if edge < 0.07 {
        hit.albedo = WHITE * 0.9;
    }

    return light_room(hit, r, room_ao(p - r.mn, hit.n, r.mx - r.mn));
}

// `albedo` with the wall's picture over it, if wall `axis` of room `r` has one at (`u`, `y`)
// and it clears the wall's door.
fn hang_picture(albedo: vec3<f32>, p: vec3<f32>, r: Room, axis: u32, u: f32, y: f32) -> vec3<f32> {
    let centre = (r.mn + r.mx) * 0.5;
    let side = select(p.z > centre.z, p.x > centre.x, axis == 0u);
    let wall = axis * 2u + select(0u, 1u, side);
    let len = select(r.mx.x - r.mn.x, r.mx.z - r.mn.z, axis == 0u);
    let pic = picture_place(r.h, wall, len);
    let q = vec2<f32>(u, y) - pic.xy;
    if pic.z == 0.0 || any(abs(q) > pic.zw) {
        return albedo;
    }

    // Skip pictures that would overlap the door of this wall.
    var at = p;
    if axis == 0u {
        at.z = r.mn.z + pic.x;
    } else {
        at.x = r.mn.x + pic.x;
    }

    at.y = r.mn.y + pic.y;
    if opening(at, axis, r.storey).x < pic.z + 0.15 {
        return albedo;
    }

    let k = pcg(r.h ^ ((wall + 1u) * 0x85EBCA6Bu));
    return picture_color(k, q, pic.zw);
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

        return shade_wall(p, rd, r, axis, o.x, o.y > 0.5);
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
        flat_hit.albedo = wall_albedo(r.h, glass.x + glass.z, glass.y - r.mn.y);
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

// Base colour of the outer wall: grey concrete, or plaster in one of five pastel tones for
// the historic styles, picked by the seed.
fn facade_albedo() -> vec3<f32> {
    if style() == 0u {
        return vec3<f32>(0.52, 0.50, 0.47);
    }

    if style() == 4u {
        return vec3<f32>(0.50, 0.25, 0.16);
    }

    let tones = array<vec3<f32>, 5>(
        vec3<f32>(0.80, 0.72, 0.58),
        vec3<f32>(0.78, 0.62, 0.40),
        vec3<f32>(0.80, 0.63, 0.57),
        vec3<f32>(0.62, 0.66, 0.70),
        vec3<f32>(0.74, 0.70, 0.60),
    );
    // Gruenderzeit starts two tones further along, so it never shares Altbau's colour.
    let ornate = select(0u, 2u, style() == 3u);
    return tones[(pcg(seed() + 3u) + ornate) % 5u] * 0.72;
}

// Old-town plaster: a string course at each storey line, stucco lintels over Altbau
// windows, and an archivolt with keystone around arched ones. Gruenderzeit adds a
// rusticated ground floor, pilasters between the bays and pediments over the windows of
// the second (triangular) and third (segmental) storeys.
fn plaster(local: vec2<f32>, f: vec2<f32>, n: vec3<f32>, s: Shape) -> vec3<f32> {
    let base = facade_albedo();
    let light = base * 1.15;
    var albedo = base * (0.95 + 0.05 * hash2f(local * 31.0));
    let cx = (s.lo.x + s.hi.x) * 0.5;
    let ornate = style() == 3u;
    let storey = storey_at(local.y);

    if ornate && storey == 0 && fract(f.y / 0.4) < 0.06 {
        // Rustication: horizontal grooves on the ground floor.
        albedo *= 0.75;
    }

    if ornate && storey > 0 {
        // Pilasters: raised strips at the bay edges, with a shadowed flank.
        let edge = min(f.x, g.cell.x - f.x);
        if edge < 0.24 {
            albedo = select(light, base * 0.6, edge > 0.2);
        }
    }

    // String course: a ledge at the storey line, shadowed underneath.
    if f.y < 0.12 {
        albedo = light;
    } else if f.y < 0.16 || f.y > storey_height(storey) - 0.03 {
        albedo *= 0.7;
    }

    if s.arch {
        // Archivolt ring and keystone.
        let c = vec2<f32>(cx, spring(s));
        let r = (s.hi.x - s.lo.x) * 0.5;
        let ring = length(f - c) - r;
        if f.y > c.y && ring > 0.0 && ring < 0.12 {
            albedo = light;
        }

        if abs(f.x - cx) < 0.09 + (f.y - s.hi.y) * 0.25 && f.y > s.hi.y - 0.02 && f.y < s.hi.y + 0.22 {
            albedo = light * 1.05;
        }
    } else {
        // Lintel: a cornice over the window with a shadow line under it, crowned by a
        // pediment on the Gruenderzeit second and third storeys.
        let over = f.y - s.hi.y;
        let half = (s.hi.x - s.lo.x) * 0.5 + 0.16;
        let across = abs(f.x - cx) / half;
        var crown = 0.26;
        if ornate && storey == 1 {
            crown = 0.12 + 0.3 * (1.0 - across);
        } else if ornate && storey == 2 {
            crown = 0.12 + 0.2 * sqrt(max(1.0 - across * across, 0.0));
        }

        if across < 1.0 && over > 0.04 && over < crown {
            albedo = select(light, base * 0.55, over < 0.07);
            if over > 0.12 && over < crown - 0.05 {
                // Recessed tympanum inside the pediment.
                albedo = base * 0.92;
            }
        }
    }

    let uplight = vec3<f32>(1.0, 0.6, 0.3) * 0.06 * exp(-local.y * 0.12) * (1.0 - daylight());
    return albedo * (sun_light(n) + sky_ambient() * 0.75 + uplight);
}

// Exposed brick from the texture, with a soldier course (bricks on end) over each window and a
// darker plinth on the ground floor.
fn brick(local: vec2<f32>, fl: vec2<f32>, f: Face, s: Shape) -> vec3<f32> {
    let uv = local / BRICK_TILE;
    let ddx = vec2<f32>(dot(DPDX, f.tangent), dot(DPDX, f.bitangent)) / BRICK_TILE;
    let ddy = vec2<f32>(dot(DPDY, f.tangent), dot(DPDY, f.bitangent)) / BRICK_TILE;
    var albedo = textureSampleGrad(bricks, brick_sampler, uv, ddx, ddy).rgb;

    let cx = (s.lo.x + s.hi.x) * 0.5;
    let over = fl.y - s.hi.y;
    if abs(fl.x - cx) < (s.hi.x - s.lo.x) * 0.5 + 0.1 && over > 0.0 && over < 0.25 {
        let joint = fract((fl.x - cx) / 0.085) < 0.14 || over > 0.23;
        albedo = select(vec3<f32>(0.42, 0.19, 0.12) * (0.9 + 0.2 * hash2f(vec2<f32>(floor((fl.x - cx) / 0.085), local.y))), vec3<f32>(0.55), joint);
    }

    if local.y < 0.6 {
        albedo *= 0.6;
    }

    let uplight = vec3<f32>(1.0, 0.6, 0.3) * 0.06 * exp(-local.y * 0.12) * (1.0 - daylight());
    return albedo * (sun_light(f.normal) + sky_ambient() * 0.75 + uplight);
}

// Precast concrete panels with seams at the storey lines.
fn concrete(local: vec2<f32>, f: vec2<f32>, n: vec3<f32>) -> vec3<f32> {
    let storey = storey_at(local.y);
    let panel = vec2<f32>(floor(local.x / g.cell.x), f32(storey));
    let tone = 0.9 + 0.15 * hash2f(panel + 31.0);
    let grain = 0.94 + 0.06 * hash2f(local * 23.0);
    let seam = min(f.y, storey_height(storey) - f.y);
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

// Window frame and glazing bars at `q` (cell space) on the glass plane, as coverage in
// [0, 1]. Modern windows pick their mullions per window; Altbau windows share a T or +
// frame per building; arched windows get a transom at the spring line and a fan above.
fn frame_mask(q: vec2<f32>, s: Shape, h: u32) -> f32 {
    let w = select(0.06, 0.075, s.style == 1u || s.style == 2u);
    var m = 1.0 - smoothstep(w - 0.01, w, -window_dist(q, s));
    let cx = (s.lo.x + s.hi.x) * 0.5;
    let sp = spring(s);
    switch s.style {
        case 0u: {
            if rnd(h, 24u) < 0.65 {
                m = max(m, bar(q.x - cx, 0.03));
            }

            if rnd(h, 25u) < 0.5 {
                m = max(m, bar(q.y - (s.hi.y - 0.55), 0.03));
            }
        }
        case 4u: {
            // Shopfront: a central mullion and a transom light at the top.
            m = max(m, bar(q.x - cx, 0.035));
            m = max(m, bar(q.y - (s.hi.y - 0.4), 0.03));
        }
        case 1u: {
            let cross = (pcg(seed() + 77u) & 1u) == 1u;
            let transom = mix(s.lo.y, s.hi.y, select(0.72, 0.62, cross));
            m = max(m, bar(q.y - transom, 0.04));
            if cross || q.y < transom {
                m = max(m, bar(q.x - cx, 0.035));
            }
        }
        default: {
            m = max(m, bar(q.y - sp, 0.035));
            m = max(m, bar(q.x - cx, 0.03));
            if q.y > sp {
                let rel = q - vec2<f32>(cx, sp);
                let step_a = PI / 4.0;
                let a = atan2(rel.y, rel.x) / step_a;
                m = max(m, bar(abs(fract(a + 0.5) - 0.5) * step_a * length(rel), 0.022));
            }
        }
    }

    return m;
}

// Everything seen through one window opening: reveal, frame, glass, room.
fn window(world: vec3<f32>, f: Face, cell: vec2<f32>, fl: vec2<f32>, h: u32, s: Shape) -> vec3<f32> {
    let rd_w = normalize(world - eye());
    let rd = vec3<f32>(dot(rd_w, f.tangent), dot(rd_w, f.bitangent), -dot(rd_w, f.normal));
    let ro = vec3<f32>(fl, 0.0);

    // Step back to the glass plane; if that leaves the opening, the ray hit the reveal.
    let g_pos = ro + rd * (INSET / rd.z);
    if window_dist(g_pos.xy, s) > 0.0 {
        let n2 = window_inward(g_pos.xy, s);
        let reveal_n = f.tangent * n2.x + f.bitangent * n2.y;
        return facade_albedo() * 0.8 * (sun_light(reveal_n) + sky_ambient() * 0.45);
    }

    let paint = select(vec3<f32>(0.10, 0.10, 0.11), vec3<f32>(0.80, 0.78, 0.73), s.style == 1u || s.style == 2u);
    let frame_col = paint * (sun_light(f.normal) + sky_ambient() * 0.8);
    let frame = frame_mask(g_pos.xy, s, h);

    // The room behind this window, traced in world space so every window of a room agrees.
    let glass_pos = world + rd_w * (INSET / rd.z);
    let storey = i32(cell.y);
    let start = grid_cell(glass_pos - f.normal * 0.05);
    var interior_col: vec3<f32>;
    if g.mode.x > 1.5 {
        interior_col = atlas_room(g_pos, rd, storey, h);
    } else {
        interior_col = interior(glass_pos, rd_w, start, storey);
    }

    let room_hash = room_at(start, storey).h;
    var drape = drapes(vec3<f32>(g_pos.xy, 0.0), rd, h, room_hash, vec3<f32>(g.cell.x, storey_height(storey), 1.0));
    if is_shop(storey) {
        drape.a = 0.0;
    }

    let room = mix(interior_col, drape.rgb, drape.a);

    let cos_t = abs(rd.z);
    let fresnel = 0.04 + 0.96 * pow(1.0 - cos_t, 5.0);
    let reflectivity = clamp(g.look.x * (0.25 + 0.75 * fresnel), 0.0, 1.0);
    let reflection = sky(reflect(rd_w, f.normal));
    let glass = mix(room * vec3<f32>(0.88, 0.92, 0.94), reflection, reflectivity);

    return mix(glass, frame_col, frame);
}

// Shop sign on the fascia above a shopfront, at `fl` (cell space) of the cell whose shop is
// seeded with `room`: colour (rgb) and coverage (a). Blocky lettering, lit after dark while
// the shop is.
fn shop_sign(fl: vec2<f32>, s: Shape, room: u32) -> vec4<f32> {
    let lo = vec2<f32>(s.lo.x, s.hi.y + 0.2);
    let hi = vec2<f32>(s.hi.x, storey_height(0) - 0.2);
    if any(fl < lo) || any(fl > hi) {
        return vec4<f32>(0.0);
    }

    let uv = (fl - lo) / (hi - lo);
    let board = fabric(rnd(room, 70u)) * 0.8;
    let ink = select(WHITE, vec3<f32>(0.95, 0.80, 0.35), rnd(room, 71u) < 0.4);
    // Letters on a 3x5 pixel grid, eight of them across the middle of the board.
    let glyph = vec2<f32>((uv.x - 0.12) / 0.76 * 8.0, (uv.y - 0.22) / 0.56);
    let px = vec2<i32>(i32(floor(fract(glyph.x) * 4.0)), i32(floor(glyph.y * 5.0)));
    let letter = i32(floor(glyph.x));
    let on = glyph.x > 0.0 && glyph.x < 8.0 && glyph.y > 0.0 && glyph.y < 1.0 && px.x < 3
        && rnd(hash3(letter, px.x * 5 + px.y, room), 72u) < 0.55;
    let lit = select(0.0, 1.0, shop_lit(room)) * (1.0 - daylight() * 0.8);
    let light = sun_light(vec3<f32>(0.0, 0.0, 1.0)) * 0.3 + sky_ambient();
    if on {
        return vec4<f32>(ink * (light + vec3<f32>(lit * 2.5)), 1.0);
    }

    return vec4<f32>(board * (light + vec3<f32>(lit * 0.3)), 1.0);
}

fn facade(world: vec3<f32>, f: Face) -> vec3<f32> {
    let local = vec2<f32>(dot(world - f.origin, f.tangent), dot(world - f.origin, f.bitangent));
    let storey = storey_at(local.y);
    let cell = vec2<f32>(floor(local.x / g.cell.x), f32(storey));
    let fl = vec2<f32>(local.x - cell.x * g.cell.x, local.y - storey_base(storey));
    let fi = u32(dot(f.normal, vec3<f32>(1.0, 2.0, 3.0)) + 4.0);
    let h = hash3(i32(cell.x), storey, fi * 131u + seed());

    let shape = window_shape(storey);
    if window_dist(fl, shape) < 0.0 {
        return window(world, f, cell, fl, h, shape);
    }

    if shape.style == 4u {
        let room = room_at(grid_cell(world - f.normal * 0.05), 0).h;
        let sign = shop_sign(fl, shape, room);
        if sign.a > 0.0 {
            return sign.rgb;
        }
    }

    // Sill: a lighter ledge under each window, deeper on historic facades.
    let lip = select(0.08, 0.14, shape.style == 1u || shape.style == 2u);
    let sill = fl.y > shape.lo.y - lip && fl.y <= shape.lo.y && fl.x > shape.lo.x - lip && fl.x < shape.hi.x + lip;
    if sill {
        return vec3<f32>(0.62, 0.61, 0.58) * (sun_light(vec3<f32>(0.0, 1.0, 0.0)) + sky_ambient());
    }

    if style() == 0u {
        return concrete(local, fl, f.normal);
    }

    if style() == 4u {
        return brick(local, fl, f, shape);
    }

    return plaster(local, fl, f.normal, shape);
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
    set_building(in.building);
    let f = face(in.face);
    let p = in.local;
    // Derivatives first, while control flow is still uniform. Back faces are culled by the
    // pipeline (every quad winds counter-clockwise seen from outside).
    let edge = quad_edges(p, f);
    let edge_px = edge / max(fwidth(edge), 1e-4);
    DPDX = dpdx(p);
    DPDY = dpdy(p);

    var col: vec3<f32>;
    if in.face < 4u {
        col = facade(p, f);
    } else {
        col = roof(p, f);
    }

    let to = p - eye();
    col = fog(col, normalize(to), length(to));
    var out = tonemap(col);
    if g.look.w > 0.5 {
        let line = 1.0 - smoothstep(1.0, 2.0, edge_px);
        out = mix(out, vec3<f32>(0.2, 0.95, 1.0), line);
    }

    return vec4<f32>(out, 1.0);
}

// Balconies
//
// Real geometry, unlike everything behind the glass: a concrete slab with a railing on three
// sides in front of some windows. Each building instance walks a fixed grid of
// BALCONY_COLUMNS x BALCONY_STOREYS cells on each of its four facades and collapses the cells
// without a balcony to nothing. Balconies stack in columns, as on real buildings.

const BALCONY_COLUMNS: u32 = 16u;
const BALCONY_STOREYS: u32 = 30u;
// Parts per balcony: six slab faces, then the front, left and right railing.
const BALCONY_PARTS: u32 = 9u;
const BALCONY_DEPTH: f32 = 1.2;
const SLAB: f32 = 0.18;
const RAIL: f32 = 1.0;

struct BalconyOut {
    @builtin(position) clip: vec4<f32>,
    // Position in the building's frame.
    @location(0) local: vec3<f32>,
    // Outward normal of the part (railings: the facade side flips in the fragment shader).
    @location(1) @interpolate(flat) normal: vec3<f32>,
    // Along the railing and up from the slab, metres; unused on the slab.
    @location(2) uv: vec2<f32>,
    @location(3) @interpolate(flat) part: u32,
    @location(4) @interpolate(flat) building: u32,
}

// Whether window column `col` of facade `fi`, storey `storey`, has a balcony.
fn has_balcony(fi: u32, col: i32, storey: i32) -> bool {
    let columns = i32(round(face(fi).size.x / g.cell.x));
    if storey < 1 || storey >= storeys() || col >= columns {
        return false;
    }

    let stack = hash3(col, i32(fi), seed() + 911u);
    return rnd(stack, 0u) < B.floors.z && rnd(hash3(col, storey, stack), 1u) < 0.85;
}

// Corner `k` (0..5, two triangles) of face `j` (0..5: -x, +x, -y, +y, -z, +z) of the unit
// cube, wound counter-clockwise seen from outside.
fn cube_corner(j: u32, k: u32) -> vec3<f32> {
    let quad = array<vec2<f32>, 6>(
        vec2<f32>(0.0, 0.0), vec2<f32>(1.0, 0.0), vec2<f32>(1.0, 1.0),
        vec2<f32>(0.0, 0.0), vec2<f32>(1.0, 1.0), vec2<f32>(0.0, 1.0),
    );
    let c = quad[k];
    let hi = (j & 1u) == 1u;
    let w = select(0.0, 1.0, hi);
    // Swap the in-plane axes on the low faces so both faces of a pair wind outwards.
    let a = select(c.yx, c, hi);
    switch j / 2u {
        case 0u: { return vec3<f32>(w, a.x, a.y); }
        case 1u: { return vec3<f32>(a.y, w, a.x); }
        default: { return vec3<f32>(a.x, a.y, w); }
    }
}

fn cube_normal(j: u32) -> vec3<f32> {
    var n = vec3<f32>(0.0);
    n[j / 2u] = select(-1.0, 1.0, (j & 1u) == 1u);
    return n;
}

@vertex
fn vs_balcony(@builtin(vertex_index) vi: u32, @builtin(instance_index) bi: u32) -> BalconyOut {
    set_building(bi);
    var out: BalconyOut;
    out.building = bi;
    out.clip = vec4<f32>(2.0, 2.0, 2.0, 1.0);

    let k = vi % 6u;
    let part = (vi / 6u) % BALCONY_PARTS;
    let cell = vi / (6u * BALCONY_PARTS);
    let col = i32(cell % BALCONY_COLUMNS);
    let storey = i32((cell / BALCONY_COLUMNS) % BALCONY_STOREYS);
    let fi = cell / (BALCONY_COLUMNS * BALCONY_STOREYS);
    if fi >= 4u || !has_balcony(fi, col, storey) {
        return out;
    }

    // Balcony frame: x along the facade, y up, z out of the wall.
    let f = face(fi);
    let x0 = f32(col) * g.cell.x + 0.15;
    let width = g.cell.x - 0.3;
    let base = storey_base(storey);
    var q: vec3<f32>;
    var n: vec3<f32>;
    if part < 6u {
        let c = cube_corner(part, k);
        q = vec3<f32>(x0 + c.x * width, base - SLAB + c.y * SLAB, c.z * BALCONY_DEPTH);
        n = cube_normal(part);
        out.uv = vec2<f32>(0.0);
    } else {
        let quad = array<vec2<f32>, 6>(
            vec2<f32>(0.0, 0.0), vec2<f32>(1.0, 0.0), vec2<f32>(1.0, 1.0),
            vec2<f32>(0.0, 0.0), vec2<f32>(1.0, 1.0), vec2<f32>(0.0, 1.0),
        );
        let c = quad[k];
        let y = base + c.y * RAIL;
        switch part {
            case 6u: {
                q = vec3<f32>(x0 + c.x * width, y, BALCONY_DEPTH);
                n = vec3<f32>(0.0, 0.0, 1.0);
                out.uv = vec2<f32>(c.x * width, c.y * RAIL);
            }
            case 7u: {
                q = vec3<f32>(x0, y, c.x * BALCONY_DEPTH);
                n = vec3<f32>(-1.0, 0.0, 0.0);
                out.uv = vec2<f32>(c.x * BALCONY_DEPTH, c.y * RAIL);
            }
            default: {
                q = vec3<f32>(x0 + width, y, c.x * BALCONY_DEPTH);
                n = vec3<f32>(1.0, 0.0, 0.0);
                out.uv = vec2<f32>(c.x * BALCONY_DEPTH, c.y * RAIL);
            }
        }
    }

    let local = f.origin + f.tangent * q.x + f.bitangent * q.y + f.normal * q.z;
    out.local = local;
    out.normal = f.tangent * n.x + f.bitangent * n.y + f.normal * n.z;
    out.part = part;
    out.clip = g.view_proj * vec4<f32>(local + origin(), 1.0);
    return out;
}

@fragment
fn fs_balcony(in: BalconyOut) -> @location(0) vec4<f32> {
    set_building(in.building);
    let to = in.local - eye();
    var n = in.normal;
    var albedo: vec3<f32>;
    if in.part < 6u {
        albedo = select(facade_albedo(), vec3<f32>(0.55, 0.54, 0.52), style() == 0u) * 0.9;
    } else {
        // Railings are see-through on both sides; light the side facing the eye.
        n = select(n, -n, dot(n, to) > 0.0);
        if style() == 0u {
            // Modern: a solid parapet panel.
            albedo = vec3<f32>(0.50, 0.49, 0.47);
        } else {
            // Wrought iron: top and bottom rails, bars, and a band of rings.
            let rails = in.uv.y > RAIL - 0.06 || (in.uv.y > 0.06 && in.uv.y < 0.1);
            let bars = fract(in.uv.x / 0.12) < 0.2;
            let ring = abs(length(vec2<f32>(fract(in.uv.x / 0.24) - 0.5, (in.uv.y - 0.8) / 0.24)) - 0.35) < 0.06;
            if !(rails || bars || ring) || in.uv.y < 0.06 {
                discard;
            }

            albedo = vec3<f32>(0.06, 0.06, 0.07);
        }
    }

    let underside = select(1.0, 0.6, n.y < -0.5);
    let uplight = vec3<f32>(1.0, 0.6, 0.3) * 0.06 * exp(-in.local.y * 0.12) * (1.0 - daylight());
    var col = albedo * (sun_light(n) + sky_ambient() * 0.75 * underside + uplight);
    col = fog(col, normalize(to), length(to));
    return vec4<f32>(tonemap(col), 1.0);
}

// Cubemap atlas
//
// The classic interior-mapping shortcut, for comparison: every window looks into its own box
// one cell deep and shows one of ATLAS_ROOMS rooms, baked each frame into a cube-face atlas by
// tracing a single room from its centre (fs_bake). Rooms no longer connect through doors or
// across corners, which is what the traced mode fixes.

// Direction through texel `uv` (in [-1, 1]^2) of cube face `j` (0..5: -x, +x, -y, +y, -z, +z).
fn cube_dir(j: u32, uv: vec2<f32>) -> vec3<f32> {
    let s = select(-1.0, 1.0, (j & 1u) == 1u);
    switch j / 2u {
        case 0u: { return vec3<f32>(s, uv.y, uv.x); }
        case 1u: { return vec3<f32>(uv.x, s, uv.y); }
        default: { return vec3<f32>(uv.x, uv.y, s); }
    }
}

// Atlas coordinates of direction `d` in room `room`; inverse of `cube_dir`.
fn atlas_uv(d: vec3<f32>, room: u32) -> vec2<f32> {
    let a = abs(d);
    var j: u32;
    var uv: vec2<f32>;
    if a.x >= a.y && a.x >= a.z {
        j = select(0u, 1u, d.x > 0.0);
        uv = d.zy / a.x;
    } else if a.y >= a.z {
        j = select(2u, 3u, d.y > 0.0);
        uv = d.xz / a.y;
    } else {
        j = select(4u, 5u, d.z > 0.0);
        uv = d.xy / a.z;
    }

    let inset = 0.5 / ATLAS_TILE;
    let t = clamp(uv * 0.5 + 0.5, vec2<f32>(inset), vec2<f32>(1.0 - inset));
    return (vec2<f32>(f32(j), f32(room)) + t) / vec2<f32>(6.0, f32(ATLAS_ROOMS));
}

// The canonical room baked into atlas row `v`: one cell wide and deep, an upper storey high,
// at the corner of the first building, with its window wall at its low z face.
fn bake_room(v: u32) -> Room {
    var r: Room;
    r.storey = 1;
    r.mn = vec3<f32>(-half_size().x, storey_base(1), -half_size().y);
    r.mx = r.mn + vec3<f32>(g.cell.x, g.cell.y, g.cell.x);
    r.h = hash3(i32(v), 7, seed() + 4242u);
    r.back = 2u;
    return r;
}

// What a window shows in atlas mode: the ray from the glass at `gp` (window space: x along the
// facade, y up from the storey floor, z into the building) meets the window's box, and the
// direction from the box centre to that point looks up room `h % ATLAS_ROOMS`.
fn atlas_room(gp: vec3<f32>, rd: vec3<f32>, storey: i32, h: u32) -> vec3<f32> {
    let size = vec3<f32>(g.cell.x, storey_height(storey), g.cell.x);
    let o = vec3<f32>(gp.xy, 0.0);
    let inv = safe_inv(rd);
    let tf = max((vec3<f32>(0.0) - o) * inv, (size - o) * inv);
    let t = min(min(tf.x, tf.y), tf.z);
    let c = size * 0.5;
    let baked = vec3<f32>(g.cell.x, g.cell.y, g.cell.x) * 0.5;
    let d = (o + rd * t - c) / c * baked;
    let uv = atlas_uv(d, h % ATLAS_ROOMS);
    return textureSampleLevel(atlas, atlas_sampler, uv, 0.0).rgb * ATLAS_SCALE;
}

// Bake pass: one texel of the atlas, tracing the canonical room of its row from the centre.
@fragment
fn fs_bake(in: SkyOut) -> @location(0) vec4<f32> {
    B = g.buildings[0];
    let tile = floor(in.clip.xy / ATLAS_TILE);
    let uv = fract(in.clip.xy / ATLAS_TILE) * 2.0 - 1.0;
    let r = bake_room(u32(tile.y));
    let ro = (r.mn + r.mx) * 0.5;
    EYE = ro;
    BAKING = true;
    let rd = normalize(cube_dir(u32(tile.x), uv));

    let inv = safe_inv(rd);
    let tf = max((r.mn - ro) * inv, (r.mx - ro) * inv);
    let t = min(min(tf.x, tf.y), tf.z);
    let p = ro + rd * t;
    var col: vec3<f32>;
    let item = nearest_item(ro, rd, r, t);
    if g.look.y > 0.5 && item.y < 50.0 {
        col = shade_item(ro, rd, r, u32(item.y), item.x);
    } else if t == tf.y {
        col = shade_slab(p, rd, r);
    } else {
        col = shade_wall(p, rd, r, select(1u, 0u, t == tf.x), 1.0, false);
    }

    return vec4<f32>(col / ATLAS_SCALE, 1.0);
}
