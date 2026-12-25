// What the light probes have learned goes over into what is shown, a share of the
// difference at every picture (docs/RENDERING.md -> "Bounced light"): the probes learn by
// turns, from few rays each, and all of them change together here. Only those that have
// learned something lately are asked for.
//
// Concatenated after `light_probes.wgsl`.

// The learned light: the rows of the texture's two pictures of light as they lie there,
// from the top, and below them one texel a probe, its mean light and in alpha 0 when it
// knows nothing, and less for one that has just begun: there nothing was shown before. As
// far as those around it have come, so much of its light it begins with, which is how much
// less than -1 that is.
@group(0) @binding(17) var probe_known: texture_2d<f32>;

struct ProbeDue {
    // How much of the difference is shown now.
    share: f32,
    // Twice the number of a pair of probes, and 1 more for one that then shows all it knows.
    pairs: array<u32>,
};

@group(0) @binding(18) var<storage, read> probe_due: ProbeDue;
// What every probe shows: its two pictures of light, and its mean, four half floats each.
@group(0) @binding(19) var<storage, read_write> probe_has: array<vec2<u32>>;
@group(0) @binding(26) var probe_texture: texture_storage_2d<rgba16float, write>;

const PROBE_LIGHT_SIDE: u32 = u32(PROBE_LIGHT_TEXELS);
const PROBE_HELD: u32 = 2u * PROBE_LIGHT_SIDE * PROBE_LIGHT_SIDE + 1u;

// One texel of a probe's goes on from what the word at `held` has to what is known at `known`.
fn probe_show(held: u32, known: vec2<i32>, shown: vec2<i32>, state: f32, share: f32) {
    let learned = textureLoad(probe_known, known, 0);
    var light = learned * vec4<f32>(vec3<f32>(-1.0 - state), 1.0);
    if (state > 0.0) {
        let before = vec4<f32>(unpack2x16float(probe_has[held].x), unpack2x16float(probe_has[held].y));
        light = mix(before, learned, share);
    }
    probe_has[held] = vec2<u32>(pack2x16float(light.xy), pack2x16float(light.zw));
    textureStore(probe_texture, shown, light);
}

// A pair of probes: the two pictures of light of each.
@compute @workgroup_size(7, 7, 4)
fn show_probes(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_id) texel: vec3<u32>) {
    let due = probe_due.pairs[group.x];
    let probe = (due >> 1u) * 2u + (texel.z & 1u);
    let below = texel.z >> 1u;
    let size = vec3<u32>(env.probe_size.xyz);
    let slot = vec3<f32>(vec3<u32>(probe % size.x, probe / size.x % size.y, probe / (size.x * size.y) % size.z));
    let level = probe / (size.x * size.y * size.z);
    let light_rows = 2.0 * probe_shine_below();
    let mean = vec2<i32>(vec2<f32>(slot.x + env.probe_size.x * slot.y, light_rows + slot.z + env.probe_size.z * f32(level)));
    let state = textureLoad(probe_known, mean, 0).a;
    // One that knows nothing.
    if (state == 0.0) {
        return;
    }
    let share = select(probe_due.share, 1.0, (due & 1u) != 0u);
    let first = vec2<i32>(probe_light_corner(slot, level)) + vec2<i32>(texel.xy) + vec2<i32>(0, i32(below) * i32(probe_shine_below()));
    let held = probe * PROBE_HELD;
    probe_show(held + (below * PROBE_LIGHT_SIDE + texel.y) * PROBE_LIGHT_SIDE + texel.x, first - vec2<i32>(0, i32(probe_light_top())), first, state, share);
    if (texel.x + texel.y + below == 0u) {
        probe_show(held + PROBE_HELD - 1u, mean, vec2<i32>(probe_mean_texel(slot, level)), state, share);
    }
}
