// An effect's numbers (docs/EFFECTS.md -> "How it runs"): the structs of
// `effects/params.zig` field by field, and the arithmetic `random.zig` and
// `noise.zig` do on the processor. In front of every `effects_*.wgsl` that
// reads a particle; `gpu/effects_sim_tests.zig` holds the two sides together.

struct Particle {
    position: vec3<f32>,
    age: f32,
    velocity: vec3<f32>,
    // 0: an empty place.
    life: f32,
    size: f32,
    turn: f32,
    spin: f32,
    own: f32,
    emitter: u32,
    serial: u32,
    flags: u32,
    travelled: f32,
};

struct Force {
    // kind, octaves, toward, 0.
    kind: vec4<u32>,
    // strength, grip, radius, arrive.
    amount: vec4<f32>,
    // Its middle; the width of one curl.
    at: vec4<f32>,
    // The axis or the direction; how fast the noise changes.
    axis: vec4<f32>,
    // inward, lift, gust, 0.
    more: vec4<f32>,
};

struct Emitter {
    // First place, places, seed, flags.
    places: vec4<u32>,
    // First table row, forces, the picture's layer, the picture's flags.
    refer: vec4<u32>,
    // The parent's first place, its places, children a parent's place, event.
    parent: vec4<u32>,
    // Shape, collide, on_hit, first surface point.
    kinds: vec4<u32>,
    // radius, inner, arc, spread.
    shape: vec4<f32>,
    // A box's sides or a line's end; children a second.
    extent: vec4<f32>,
    // Where it is in the effect; outward.
    offset: vec4<f32>,
    // Which way; how much of the effect's movement it takes.
    direction: vec4<f32>,
    // speed low and high, life low and high.
    speed_life: vec4<f32>,
    // size low and high, turn low and high.
    size_turn: vec4<f32>,
    // spin low and high, gravity, drag.
    motion: vec4<f32>,
    // bounce, slide, surface points, how firmly the weather's wind takes it.
    contact: vec4<f32>,
    // glow, width over height, stretch, vary.
    look: vec4<f32>,
    // lit, soft (less than nothing: a share of its size), nearer, distort.
    surface: vec4<f32>,
    // columns, rows, frames a second, frames.
    sheet: vec4<f32>,
    // The slowest the curves by speed know, one over how much faster the
    // fastest is, 0, 0.
    by_speed: vec4<f32>,
    forces: array<Force, 6>,
};

// One emitter that is drawn.
struct Show {
    // Where its effect is in this picture; how large it plays.
    place: vec4<f32>,
    turned: vec4<f32>,
    // Seconds the picture is behind the last step; the share of its particles
    // that is drawn; how much larger each is for that; how much is left of it.
    more: vec4<f32>,
    // Its emitter; its picture (`Drawn.picture`); how much denser each is for
    // those left out (an f32, read with bitcast); its layer.
    ids: vec4<u32>,
    // How far the top of each leans in the wind, in metres for each metre it
    // is high; 0.
    lean: vec4<f32>,
};

// What a lit emitter has in the air, as one soft cloud (`effects_cloud.wgsl`).
struct Cloud {
    // Its middle; how many square metres all of it hides, side by side.
    middle: vec4<f32>,
    // The inverse of how it spreads: xx, yy, zz; how thick it is.
    main: vec4<f32>,
    // The same: xy, xz, yz; how wide its puffs are, most of them.
    mixed: vec4<f32>,
};

// How many square metres a puff of that size hides: a puff is no square, and
// thin at its rim.
fn puff_hides(solid: f32, width: f32, height: f32) -> f32 {
    return 0.22 * clamp(solid, 0.0, 1.0) * width * height;
}

// The camera as the drawing passes need it.
struct Look {
    view_proj: mat4x4<f32>,
    // Where it is; 1 when it sees in perspective.
    eye: vec4<f32>,
    // Its axes; metres a pixel covers one metre off (or anywhere, for a
    // camera without perspective).
    right: vec4<f32>,
    // Which sizes are drawn (`effects_draw.zig`: `Look.up`).
    up: vec4<f32>,
    // Which layer is drawn, counted from 1; 0: all of them.
    forward: vec4<f32>,
    // Half of what it sees across and up, one metre off (or anywhere); near; far.
    reach: vec4<f32>,
    // Width and height in pixels; `a` and `b` of depth = a + b / metres (or
    // a * metres + b for a camera without perspective).
    size: vec4<f32>,
    // A pixel of the picture the small particles go onto, in pixels of this
    // one, and the layer they are in, counted from 1 (0: they stay in this
    // one, `effects_small.wgsl`). The last: 1 when the picture is written as
    // light, 0 when it is written as it is shown.
    written: vec4<f32>,
};

// What the draw needs of one particle.
struct Drawn {
    middle: vec3<f32>,
    // Metres over which it fades where it meets something; less than nothing
    // are metres of itself (`effects_soft.wgsl`).
    soft: f32,
    // From the middle to its right edge.
    right: vec3<f32>,
    // The picture's layer, 8 bits of PICTURE_*, columns - 1 and rows - 1.
    picture: u32,
    up: vec3<f32>,
    frame: f32,
    color: vec4<f32>,
    // Halves: the light from its right, its left, above, below, before and
    // behind it; the heat's brightness (or how much it bends) and the heat
    // itself; how much it adds. Then its emitter, and from LAYER_SHIFT up its
    // layer.
    light: array<vec4<u32>, 3>,
    // What lies in the air before it (`effects_veil.wgsl`): its light, and how
    // much of the particle comes through.
    veil: vec4<f32>,
};

// A picture is drawn in more than one go where glass or water lies before
// some of what plays (`gpu/effects_behind.zig`); each go is a layer.
const LAYER_SHIFT: u32 = 28u;
const EMITTER_MASK: u32 = 268435455u;

// `Drawn.picture`: the layer it lies in; how far its frames shine into each
// other (`Cut.reach` of effects_pictures.zig); whether it is seen at a slant;
// what it is (below, from bit 16);
// its columns and rows, less one.
const PICTURE_PLACE: u32 = 255u;
const PICTURE_REACH_SHIFT: u32 = 8u;
// What it is on does not face the camera (a ring on the floor): it is read
// along the slant it is seen at.
const PICTURE_SLANTED: u32 = 2048u;
// It lies in the array of large pictures.
const PICTURE_LARGE: u32 = 1u;
// Two layers: how it is lit from each of six sides, how solid and how hot it is.
const PICTURE_SIX: u32 = 2u;
// Its red is heat.
const PICTURE_HOT: u32 = 4u;
// A picture for people: its colours are written as they are shown.
const PICTURE_SHOWN: u32 = 8u;
// The layer after it is its normal map.
const PICTURE_NORMAL: u32 = 16u;
// The emitter gives its heat no colours: it glows in the emitter's own.
const PICTURE_PLAIN_HEAT: u32 = 32u;
// How solid it is stands there as its square root (`sprite_paint.Opacity`).
const PICTURE_FINE: u32 = 64u;
// It is so much larger on the screen than it is that it is drawn at half the
// resolution (`effects_half.wgsl`).
const PICTURE_COARSE: u32 = 128u;

const PLACE_BITS: u32 = 18u;
const PLACE_MASK: u32 = 262143u;
// An entry that names no particle.
const NOTHING: u32 = 0xffffffffu;

struct DrawArguments {
    vertices: u32,
    instances: u32,
    first_vertex: u32,
    first_instance: u32,
};

const FLAG_EFFECT_SPACE: u32 = 1u;
const FLAG_ADDITIVE: u32 = 2u;
const FLAG_HEAT: u32 = 4u;
const FLAG_SHEET_LOOP: u32 = 8u;
const FLAG_SHEET_RANDOM: u32 = 16u;
const FLAG_SHEET_BLEND: u32 = 32u;
const FLAG_FACE_UP: u32 = 64u;
const FLAG_FACE_OUT: u32 = 128u;
const FLAG_DISTORT: u32 = 256u;
const FLAG_FACE_FRONT: u32 = 512u;
const FLAG_BY_SPEED: u32 = 1024u;

const BORN: u32 = 1u;
const DIED: u32 = 2u;
const HIT: u32 = 4u;
const STUCK: u32 = 8u;
const HITS_SHIFT: u32 = 8u;
const EVENTS: u32 = 7u;

const ROW_COLOR: u32 = 0u;
const ROW_HEAT: u32 = 1u;
const ROW_SCALE: u32 = 2u;
const ROW_FORCES: u32 = 3u;
const ROW_FORCES_MORE: u32 = 4u;
const ROW_SPEED_COLOR: u32 = 5u;
const ROW_SPEED_SCALE: u32 = 6u;

const TAU: f32 = 6.283185307179586;

// ─── Dice ───────────────────────────────────────────────────────────────────

const ROLL_LIFE: u32 = 0u;
const ROLL_SPEED: u32 = 1u;
const ROLL_CONE: u32 = 2u;
const ROLL_AROUND: u32 = 3u;
const ROLL_PLACE_A: u32 = 4u;
const ROLL_PLACE_B: u32 = 5u;
const ROLL_PLACE_C: u32 = 6u;
const ROLL_SIZE: u32 = 7u;
const ROLL_TURN: u32 = 8u;
const ROLL_SPIN: u32 = 9u;
const ROLL_OWN: u32 = 10u;
const ROLL_KEEP: u32 = 11u;

fn mixed(value: u32) -> u32 {
    let state = value * 747796405u + 2891336453u;
    let word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

// Number `which` of particle `serial`, from 0 up to but not 1.
fn roll(seed: u32, serial: u32, which: u32) -> f32 {
    return f32(mixed(serial + mixed(seed + which * 0x9E3779B9u)) >> 8u) * (1.0 / 16777216.0);
}

// ─── Turning ────────────────────────────────────────────────────────────────

fn turned_by(turned: vec4<f32>, value: vec3<f32>) -> vec3<f32> {
    let twice = cross(turned.xyz, value) * 2.0;
    return value + twice * turned.w + cross(turned.xyz, twice);
}

fn turned_back(turned: vec4<f32>, value: vec3<f32>) -> vec3<f32> {
    return turned_by(vec4<f32>(-turned.xyz, turned.w), value);
}

// Two directions across `forward` (one long): the columns.
fn frame_of(forward: vec3<f32>) -> mat2x3<f32> {
    let side = select(-1.0, 1.0, forward.z >= 0.0);
    let first = -1.0 / (side + forward.z);
    let second = forward.x * forward.y * first;
    return mat2x3<f32>(
        vec3<f32>(1.0 + side * forward.x * forward.x * first, side * second, -side * forward.x),
        vec3<f32>(second, side + forward.y * forward.y * first, -forward.y),
    );
}

// ─── Air that curls ─────────────────────────────────────────────────────────

fn mixed_four(value: vec4<u32>) -> vec4<u32> {
    let state = value * 747796405u + 2891336453u;
    let word = ((state >> ((state >> vec4<u32>(28u)) + 4u)) ^ state) * 277803737u;
    return (word >> vec4<u32>(22u)) ^ word;
}

fn slope_lane(bits: vec4<u32>) -> vec4<f32> {
    return vec4<f32>(bits & vec4<u32>(1023u)) * (1.0 / 511.5) - 1.0;
}

const CORNER_X: vec4<f32> = vec4<f32>(0.0, 1.0, 0.0, 1.0);
const CORNER_Y: vec4<f32> = vec4<f32>(0.0, 0.0, 1.0, 1.0);

// The slope of a smooth noise: which way it rises, and how fast.
fn noise_slope(place: vec3<f32>, seed: u32) -> vec3<f32> {
    let cell = floor(place);
    let part = place - cell;
    let whole = bitcast<vec3<u32>>(vec3<i32>(select(vec3<f32>(0.0), cell, abs(cell) < vec3<f32>(2e9))));
    let weight = part * part * part * (part * (part * 6.0 - 15.0) + 10.0);
    let rise = 30.0 * part * part * (part * (part - 2.0) + 1.0);
    let wx = mix(vec4<f32>(1.0 - weight.x), vec4<f32>(weight.x), CORNER_X);
    let sx = mix(vec4<f32>(-rise.x), vec4<f32>(rise.x), CORNER_X);
    let wy = mix(vec4<f32>(1.0 - weight.y), vec4<f32>(weight.y), CORNER_Y);
    let sy = mix(vec4<f32>(-rise.y), vec4<f32>(rise.y), CORNER_Y);
    let mixed_x = (vec4<u32>(whole.x) + vec4<u32>(0u, 1u, 0u, 1u)) * 73856093u;
    let mixed_y = (vec4<u32>(whole.y) + vec4<u32>(0u, 0u, 1u, 1u)) * 19349663u;
    let dx = vec4<f32>(part.x) - CORNER_X;
    let dy = vec4<f32>(part.y) - CORNER_Y;
    var out = vec3<f32>(0.0);
    for (var side = 0u; side < 2u; side = side + 1u) {
        let far = f32(side);
        let bits = mixed_four((mixed_x ^ mixed_y ^ vec4<u32>((whole.z + side) * 83492791u)) ^ vec4<u32>(seed));
        let gx = slope_lane(bits);
        let gy = slope_lane(bits >> vec4<u32>(10u));
        let gz = slope_lane(bits >> vec4<u32>(20u));
        let height = gx * dx + gy * dy + gz * (part.z - far);
        let wz = select(1.0 - weight.z, weight.z, side == 1u);
        let sz = select(-rise.z, rise.z, side == 1u);
        out = out + vec3<f32>(
            dot(wx * wy * wz, gx) + dot(sx * wy * wz, height),
            dot(wx * wy * wz, gy) + dot(wx * sy * wz, height),
            dot(wx * wy * wz, gz) + dot(wx * wy * sz, height),
        );
    }
    return out;
}

// The curling air at `place` (in curls), `time` along: about 1 long.
fn curl(place: vec3<f32>, time: f32, seed: u32, octaves: u32) -> vec3<f32> {
    var out = vec3<f32>(0.0);
    var at = place;
    var moment = time;
    var strength = 1.0 / 0.508;
    for (var octave = 0u; octave < min(octaves, 3u); octave = octave + 1u) {
        let own = seed + octave * 0x9E3779B9u;
        let first = noise_slope(vec3<f32>(at.x, at.y + moment, at.z), own);
        let second = noise_slope(vec3<f32>(at.x - moment * 0.7, at.y, at.z - moment * 0.7), own ^ 0x5bd1e995u);
        out = out + cross(first, second) * strength;
        at = at * 2.0;
        moment = moment * 1.7;
        strength = strength * 0.5;
    }
    return out;
}
