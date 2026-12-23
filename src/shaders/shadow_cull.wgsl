// Which of the kept draws throw a shadow into one part of one shadow map (docs/RENDERING.md → "Kept
// shadow maps"; `gpu/shadow_cull.zig`). One dispatch a view: each caster's box is tested against the
// view's six planes, and the number of its row goes behind those of its draw found before it. In what
// order they come doesn't matter: a shadow map keeps the nearest depth of whatever is drawn.

const instance_rows = 11u;
const argument_words = 5u;

struct View {
    planes: array<vec4<f32>, 6>,
    // Its casters among `casters`.
    first: u32,
    count: u32,
    // Where its list of rows and its draws' arguments begin.
    listed: u32,
    arguments: u32,
}

struct Run {
    // Where its rows begin in the view's list.
    first: u32,
    bounded: u32,
    unused_0: u32,
    unused_1: u32,
    // The mesh's own box: the middle, and half the size.
    middle: vec4<f32>,
    size: vec4<f32>,
}

@group(0) @binding(0) var<uniform> view: View;
@group(0) @binding(1) var<storage, read> kept: array<vec4<f32>>;
// The row, and its run.
@group(0) @binding(2) var<storage, read> casters: array<vec2<u32>>;
@group(0) @binding(3) var<storage, read> runs: array<Run>;
@group(0) @binding(4) var<storage, read_write> listed: array<u32>;
@group(0) @binding(5) var<storage, read_write> arguments: array<atomic<u32>>;

fn is_outside(row: u32, run: Run) -> bool {
    let at = row * instance_rows;
    let along_x = kept[at].xyz;
    let along_y = kept[at + 1u].xyz;
    let along_z = kept[at + 2u].xyz;
    let middle = kept[at + 3u].xyz + along_x * run.middle.x + along_y * run.middle.y + along_z * run.middle.z;
    let half_x = along_x * run.size.x;
    let half_y = along_y * run.size.y;
    let half_z = along_z * run.size.z;
    for (var index = 0u; index < 6u; index++) {
        let plane = view.planes[index];
        let reach = abs(dot(plane.xyz, half_x)) + abs(dot(plane.xyz, half_y)) + abs(dot(plane.xyz, half_z));
        // What sums of numbers this large are off by.
        let slack = 4e-6 * (dot(abs(plane.xyz), abs(middle)) + abs(plane.w)) + 1e-4;
        if (dot(plane.xyz, middle) + plane.w + reach < -slack) { return true; }
    }
    return false;
}

@compute @workgroup_size(64)
fn cull(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= view.count) { return; }
    let caster = casters[view.first + id.x];
    let run = runs[caster.y];
    if (run.bounded != 0u && is_outside(caster.x, run)) { return; }
    let place = atomicAdd(&arguments[view.arguments + caster.y * argument_words + 1u], 1u);
    listed[view.listed + run.first + place] = caster.x;
}
