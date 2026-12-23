// Which of the picks the camera sees (docs/RENDERING.md → "What hides what"; `gpu/kept_hide.zig`), and the
// gather that puts those first. Joined to `kept_gather.wgsl` and `depth_hidden.wgsl`.
//
// `hide` asks of every pick whether the pyramid hides it: one bit each. Counting the bits before a pick says
// where it goes, so the seen instances of a run stay in the order they were picked in, and the picture's
// triangles in the order they always had. `count_runs` writes how many each draw has. The hidden ones follow
// after: the shadow passes draw a run whole.

// Picks one word of bits holds, and words one span adds up.
const block_picks = 32u;
const span_blocks = 64u;
// `Run.flags`: its instances are tested; a hidden one is still drawn into the shadow maps.
const run_tested = 1u;
const run_casts = 2u;
const nowhere = 0xffffffffu;

struct Run {
    // Its picks, and how many corners one instance has.
    first: u32,
    count: u32,
    corners: u32,
    flags: u32,
    // Its mesh's own box: the middle, and half the size.
    middle: vec4<f32>,
    size: vec4<f32>,
}

@group(0) @binding(10) var<storage, read> runs: array<Run>;
// First the bits, a word a block. Then how many are seen before each block, counted from its span's first;
// then before each span.
@group(0) @binding(11) var<storage, read_write> work: array<u32>;
// The arguments of each run's draw, five words a run.
@group(0) @binding(12) var<storage, read_write> arguments: array<u32>;

// The run a pick is in: the last to begin at or before it, of those between its block's first pick's run and
// the next block's.
fn run_of(place: u32) -> u32 {
    let block = place / block_picks;
    var low = picks[sizes.first_runs + block];
    var high = picks[sizes.first_runs + block + 1u];
    while (low < high) {
        let between = (low + high + 1u) / 2u;
        if (runs[between].first <= place) { low = between; } else { high = between - 1u; }
    }
    return low;
}

fn is_seen(place: u32) -> bool {
    let run = runs[run_of(place)];
    if ((run.flags & run_tested) == 0u) { return true; }
    let pick = picks[place];
    let row = (pick & ~fresh_bit) * instance_rows;
    var model: array<vec3<f32>, 4>;
    for (var column = 0u; column < 4u; column++) {
        if ((pick & fresh_bit) != 0u) {
            model[column] = bitcast<vec3<f32>>(fresh[row + column].xyz);
        } else {
            model[column] = bitcast<vec3<f32>>(kept[row + column].xyz);
        }
    }
    if ((pick & fresh_bit) == 0u && is_leant(row)) {
        model[1] = air_axis(sizes.air, row);
        model[3] = air_middle(row, model[1]);
    }
    let center = model[0] * run.middle.x + model[1] * run.middle.y + model[2] * run.middle.z + model[3];
    let reach = abs(run.middle.xyz) + run.size.xyz;
    let summed = abs(model[0]) * reach.x + abs(model[1]) * reach.y + abs(model[2]) * reach.z + abs(model[3]);
    return !hidden(center, model[0] * run.size.x, model[1] * run.size.y, model[2] * run.size.z, summed);
}

var<workgroup> block_seen: atomic<u32>;

@compute @workgroup_size(32)
fn hide(@builtin(global_invocation_id) id: vec3<u32>, @builtin(local_invocation_index) bit: u32, @builtin(workgroup_id) block: vec3<u32>) {
    // A browser hands it over cleared, wgpu-native as the group before left it: then all would count as seen.
    if (bit == 0u) { atomicStore(&block_seen, 0u); }
    workgroupBarrier();
    if (id.x < sizes.count) {
        if (is_seen(id.x)) { atomicOr(&block_seen, 1u << bit); }
    }
    workgroupBarrier();
    if (bit == 0u) { work[block.x] = atomicLoad(&block_seen); }
}

@compute @workgroup_size(16)
fn sum_spans(@builtin(global_invocation_id) id: vec3<u32>) {
    let first = id.x * span_blocks;
    if (first >= sizes.blocks) { return; }
    var seen = 0u;
    for (var block = first; block < min(first + span_blocks, sizes.blocks); block++) {
        work[sizes.blocks + block] = seen;
        seen += countOneBits(work[block]);
    }
    work[2u * sizes.blocks + id.x] = seen;
}

@compute @workgroup_size(1)
fn sum_all() {
    let spans = (sizes.blocks + span_blocks - 1u) / span_blocks;
    var seen = 0u;
    for (var span = 0u; span < spans; span++) {
        let here = work[2u * sizes.blocks + span];
        work[2u * sizes.blocks + span] = seen;
        seen += here;
    }
}

// How many of the picks before `place` are seen.
fn seen_before(place: u32) -> u32 {
    let block = place / block_picks;
    let below = (1u << (place % block_picks)) - 1u;
    return work[2u * sizes.blocks + block / span_blocks] + work[sizes.blocks + block] + countOneBits(work[block] & below);
}

@compute @workgroup_size(16)
fn count_runs(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= sizes.runs) { return; }
    let run = runs[id.x];
    let slot = id.x * 5u;
    arguments[slot] = run.corners;
    arguments[slot + 1u] = seen_before(run.first + run.count) - seen_before(run.first);
    arguments[slot + 2u] = 0u;
    arguments[slot + 3u] = 0u;
    arguments[slot + 4u] = 0u;
}

// Where the instance of a pick goes: among the seen of its run, or after them; nowhere when nothing draws it.
fn place_for(place: u32) -> u32 {
    let run = runs[run_of(place)];
    if ((run.flags & run_tested) == 0u) { return place; }
    let before_run = seen_before(run.first);
    let before = seen_before(place) - before_run;
    if (((work[place / block_picks] >> (place % block_picks)) & 1u) != 0u) { return run.first + before; }
    if ((run.flags & run_casts) == 0u) { return nowhere; }
    return place + (seen_before(run.first + run.count) - before_run) - before;
}

@compute @workgroup_size(64)
fn gather_seen(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= sizes.count) { return; }
    let goes = place_for(id.x);
    if (goes != nowhere) { take(id.x, goes); }
}

@compute @workgroup_size(64)
fn gather_seen_moving(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= sizes.count) { return; }
    let goes = place_for(id.x);
    if (goes != nowhere) { take_moving(id.x, goes); }
}
