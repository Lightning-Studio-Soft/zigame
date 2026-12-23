// The kept draws' instances, put where every pass reads them (docs/RENDERING.md → "Kept draws";
// `gpu/kept_gather.zig`). An instance is `gpu_types.InstanceData`, 176 bytes: eleven rows, copied as whole
// numbers so that no float is touched on its way.

const instance_rows = 11u;
const model_rows = 4u;
// Set on a pick that is one of the frame's own instances and not a kept row.
const fresh_bit = 0x80000000u;

// The wind over what grows: `Air` in `environment/plant_wind.zig`.
struct Air {
    // Metres a second along X and Z, and how far the gusts have come.
    flow: vec4<f32>,
    gusts: f32,
    round: f32,
    seed: i32,
    blows: u32,
    // Turns the scene's zero is ahead of the land's.
    origin: f32,
}

struct Sizes {
    // How many instances the pass writes.
    count: u32,
    // `kept_hide.wgsl`'s: how many runs the picks are in, how many blocks of
    // picks, and where in `picks` each block's first run is.
    runs: u32,
    blocks: u32,
    first_runs: u32,
    // This frame's wind, and the last one's.
    air: Air,
    air_before: Air,
}

@group(0) @binding(0) var<uniform> sizes: Sizes;

// ── scatter: the rows that changed, from this frame's upload into the kept ones ──
@group(0) @binding(1) var<storage, read> changed: array<vec4<u32>>;
@group(0) @binding(2) var<storage, read> places: array<u32>;
@group(0) @binding(3) var<storage, read_write> written: array<vec4<u32>>;

@compute @workgroup_size(64)
fn scatter(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= sizes.count) { return; }
    let from_row = id.x * instance_rows;
    let to_row = places[id.x] * instance_rows;
    for (var row = 0u; row < instance_rows; row++) { written[to_row + row] = changed[from_row + row]; }
}

// ── gather: the picks, in the order they are drawn in ──
@group(0) @binding(4) var<storage, read> kept: array<vec4<u32>>;
@group(0) @binding(5) var<storage, read> fresh: array<vec4<u32>>;
@group(0) @binding(6) var<storage, read> picks: array<u32>;
@group(0) @binding(7) var<storage, read_write> gathered: array<vec4<u32>>;

// ── the wind: `environment/wind.zig` and `environment/plant_wind.zig` say the same on the CPU ──
fn air_corner(seed: i32, cell: vec2<i32>, x: f32, y: f32) -> f32 {
    var hash = (seed ^ (cell.x * 501125321i) ^ (cell.y * 1136930381i)) * 668265261i;
    hash = (hash >> 15u) ^ hash;
    let long = 2.41421356237;
    var slope = vec2<f32>(long, 1.0);
    if ((hash & 4i) != 0i) { slope = vec2<f32>(1.0, long); }
    if ((hash & 1i) != 0i) { slope.x = -slope.x; }
    if ((hash & 2i) != 0i) { slope.y = -slope.y; }
    return slope.x * x + slope.y * y;
}

fn air_noise(seed: i32, place: vec2<f32>) -> f32 {
    let at = place + vec2<f32>(0.04902460144, 0.02112610644);
    let floored = floor(at);
    let cell = vec2<i32>(floored);
    let near = at - floored;
    let fade = near * near * near * (near * (near * 6.0 - 15.0) + 10.0);
    let low = mix(air_corner(seed, cell, near.x, near.y), air_corner(seed, cell + vec2<i32>(1, 0), near.x - 1.0, near.y), fade.x);
    let high = mix(air_corner(seed, cell + vec2<i32>(0, 1), near.x, near.y - 1.0), air_corner(seed, cell + vec2<i32>(1, 1), near.x - 1.0, near.y - 1.0), fade.x);
    return mix(low, high, fade.y) * 0.579106986;
}

fn air_at(air: Air, foot: vec3<f32>) -> vec3<f32> {
    let place = clamp(foot.xz, vec2<f32>(-4e6), vec2<f32>(4e6)) - air.flow.zw;
    let large = air_noise(air.seed, place / 40.0);
    let small = air_noise(air.seed + 1i, place / 11.0);
    let strength = max(1.0 + air.gusts * (1.4 * large + 0.5 * small), 0.0);
    let aside = air.gusts * 0.6 * air_noise(air.seed + 2i, place / 25.0);
    let along = air.flow.xy;
    return vec3<f32>(along.x * strength - along.y * aside, length(along) * air.gusts * 0.2 * small, along.y * strength + along.x * aside);
}

// Where `axis`, from a plant's foot to its top, points in this wind.
fn air_lean(air: Air, axis: vec3<f32>, foot: vec3<f32>, share: f32) -> vec3<f32> {
    let tall = length(axis);
    if (air.blows == 0u || !(tall > 0.0) || !(share > 0.0)) { return axis; }
    let blowing = air_at(air, foot);
    let up = axis / tall;
    let level = blowing - up * dot(blowing, up);
    let pressed = dot(level, level);
    if (!(pressed > 1e-6)) { return axis; }
    let way = level / sqrt(pressed);
    let far = share * 0.4 * pressed / (pressed + 400.0);
    let sways = floor(57.6 / sqrt(clamp(tall, 0.05, 400.0))) + 1.0;
    let turns = fract(foot.x * 0.31 + foot.z * 0.47 + air.origin) + fract(air.round * sways);
    let forth = far * (1.0 + 0.35 * sin(6.28318530718 * fract(turns)));
    let across = far * 0.18 * sin(6.28318530718 * fract(turns * 2.0 + 0.2));
    let leant = up + way * forth + cross(up, way) * across;
    return leant * (tall / length(leant));
}

// A kept row's matrix as this frame draws it. How much of the wind it gives way to stands where a matrix's
// first column has its 0; its foot is half its height under its middle.
fn air_axis(air: Air, row: u32) -> vec3<f32> {
    let axis = bitcast<vec3<f32>>(kept[row + 1u].xyz);
    return air_lean(air, axis, bitcast<vec3<f32>>(kept[row + 3u].xyz) - axis * 0.5, bitcast<f32>(kept[row].w));
}

fn air_middle(row: u32, axis: vec3<f32>) -> vec3<f32> {
    return bitcast<vec3<f32>>(kept[row + 3u].xyz) + (axis - bitcast<vec3<f32>>(kept[row + 1u].xyz)) * 0.5;
}

fn is_leant(row: u32) -> bool {
    return sizes.air.blows != 0u && kept[row].w != 0u;
}

// The matrix and the normals of the kept row whose first word is `row`, leant, over what `take` copied.
fn take_leant(row: u32, to_row: u32) {
    let axis = air_axis(sizes.air, row);
    let across = bitcast<vec3<f32>>(kept[row].xyz);
    let deep = bitcast<vec3<f32>>(kept[row + 2u].xyz);
    let middle = air_middle(row, axis);
    gathered[to_row].w = 0u;
    gathered[to_row + 1u] = vec4<u32>(bitcast<vec3<u32>>(axis), 0u);
    gathered[to_row + 3u] = vec4<u32>(bitcast<vec3<u32>>(middle), kept[row + 3u].w);
    let size = dot(across, cross(axis, deep));
    if (size == 0.0) { return; }
    gathered[to_row + 4u] = vec4<u32>(bitcast<vec3<u32>>(cross(axis, deep) / size), kept[row + 4u].w);
    gathered[to_row + 5u] = vec4<u32>(bitcast<vec3<u32>>(cross(deep, across) / size), kept[row + 5u].w);
    gathered[to_row + 6u] = vec4<u32>(bitcast<vec3<u32>>(cross(across, axis) / size), kept[row + 6u].w);
}

fn take(place: u32, goes: u32) {
    let pick = picks[place];
    let from_row = (pick & ~fresh_bit) * instance_rows;
    let to_row = goes * instance_rows;
    if ((pick & fresh_bit) != 0u) {
        for (var row = 0u; row < instance_rows; row++) { gathered[to_row + row] = fresh[from_row + row]; }
    } else {
        for (var row = 0u; row < instance_rows; row++) { gathered[to_row + row] = kept[from_row + row]; }
        if (is_leant(from_row)) { take_leant(from_row, to_row); }
    }
}

@compute @workgroup_size(64)
fn gather(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= sizes.count) { return; }
    take(id.x, id.x);
}

// ── the same on a frame with 1.0's motion vectors: where each was drawn last, too ──
@group(0) @binding(8) var<storage, read> fresh_before: array<vec4<u32>>;
@group(0) @binding(9) var<storage, read_write> gathered_before: array<vec4<u32>>;

fn take_moving(place: u32, goes: u32) {
    take(place, goes);
    let pick = picks[place];
    let from_place = pick & ~fresh_bit;
    let to_row = goes * model_rows;
    // A kept row that moved is among the frame's own instances: the others stood still, or sway.
    if ((pick & fresh_bit) != 0u) {
        for (var row = 0u; row < model_rows; row++) { gathered_before[to_row + row] = fresh_before[from_place * model_rows + row]; }
    } else {
        for (var row = 0u; row < model_rows; row++) { gathered_before[to_row + row] = kept[from_place * instance_rows + row]; }
        let from_row = from_place * instance_rows;
        if (is_leant(from_row)) {
            let axis = air_axis(sizes.air_before, from_row);
            gathered_before[to_row].w = 0u;
            gathered_before[to_row + 1u] = vec4<u32>(bitcast<vec3<u32>>(axis), 0u);
            gathered_before[to_row + 3u] = vec4<u32>(bitcast<vec3<u32>>(air_middle(from_row, axis)), kept[from_row + 3u].w);
        }
    }
}

@compute @workgroup_size(64)
fn gather_moving(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= sizes.count) { return; }
    take_moving(id.x, id.x);
}
