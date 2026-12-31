// How much fire a look through a live box sees at most (docs/EFFECTS.md ->
// "Smoke and fire"): what is as bright as that is drawn in the last of the
// fire's colours, however much fuel the box was given. A sheet is measured
// the same way when it is baked (`effects/bake.zig`).

struct Heat {
    // The most there was, in parts of 1024.
    most: atomic<u32>,
    // How much light one cell of smoke stops.
    stops: f32,
    unused_a: u32,
    unused_b: u32,
    // Cells across, up and deep; how much of the most is kept: a fire that
    // burns on forgets how fiercely it began.
    cells: vec3<f32>,
    keeps: f32,
};

// The most cells a box has along one side (`most_side`, `effects/flow.zig`).
const MOST_CELLS: f32 = 160.0;

@group(0) @binding(0) var<storage, read_write> hottest: Heat;
@group(0) @binding(1) var smoothly: sampler;
@group(0) @binding(2) var stuff: texture_3d<f32>;

@compute @workgroup_size(1)
fn cs_cool() {
    atomicStore(&hottest.most, u32(f32(atomicLoad(&hottest.most)) * hottest.keeps));
}

// A look through every four by four cells, two cells at a time; the most any
// of them sees, in cells of a heat of one.
@compute @workgroup_size(8, 8)
fn cs_hottest(@builtin(global_invocation_id) column: vec3<u32>) {
    let low = vec2<f32>(column.xy * 4u);
    if (any(low >= hottest.cells.xy)) {
        return;
    }
    let cells_deep = min(hottest.cells.z, MOST_CELLS);
    let long = min(2.0, cells_deep);
    var through = 1.0;
    var seen = 0.0;
    for (var deep = 0.0; deep < cells_deep; deep = deep + long) {
        var both = vec2<f32>(0.0);
        for (var corner = 0u; corner < 4u; corner = corner + 1u) {
            let off = 1.0 + 2.0 * vec2<f32>(f32(corner & 1u), f32(corner >> 1u));
            both = both + 0.25 * textureSampleLevel(stuff, smoothly, vec3<f32>(low + off, deep + 0.5 * long) / hottest.cells, 0.0).xy;
        }
        seen = seen + through * both.y * long;
        through = through * exp(-both.x * hottest.stops * long);
    }
    atomicMax(&hottest.most, u32(seen * 1024.0));
}
