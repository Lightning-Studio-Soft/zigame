// The kept draws' instances, put where every pass reads them (docs/RENDERING.md → "Kept draws";
// `gpu/kept_gather.zig`). An instance is `gpu_types.InstanceData`, 176 bytes: eleven rows, copied as whole
// numbers so that no float is touched on its way.

const instance_rows = 11u;
const model_rows = 4u;
// Set on a pick that is one of the frame's own instances and not a kept row.
const fresh_bit = 0x80000000u;

struct Sizes {
    // How many instances the pass writes.
    count: u32,
    // `kept_hide.wgsl`'s: how many runs the picks are in, how many blocks of
    // picks, and where in `picks` each block's first run is.
    runs: u32,
    blocks: u32,
    first_runs: u32,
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

fn take(place: u32, goes: u32) {
    let pick = picks[place];
    let from_row = (pick & ~fresh_bit) * instance_rows;
    let to_row = goes * instance_rows;
    if ((pick & fresh_bit) != 0u) {
        for (var row = 0u; row < instance_rows; row++) { gathered[to_row + row] = fresh[from_row + row]; }
    } else {
        for (var row = 0u; row < instance_rows; row++) { gathered[to_row + row] = kept[from_row + row]; }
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
    // A kept row that moved is among the frame's own instances: the others stood still.
    if ((pick & fresh_bit) != 0u) {
        for (var row = 0u; row < model_rows; row++) { gathered_before[to_row + row] = fresh_before[from_place * model_rows + row]; }
    } else {
        for (var row = 0u; row < model_rows; row++) { gathered_before[to_row + row] = kept[from_place * instance_rows + row]; }
    }
}

@compute @workgroup_size(64)
fn gather_moving(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= sizes.count) { return; }
    take_moving(id.x, id.x);
}
