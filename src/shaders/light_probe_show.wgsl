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
// less than -1 that is. Half of one more says that its light is another one than it was.
@group(0) @binding(17) var probe_known: texture_2d<f32>;

struct ProbeDue {
    // How much of the difference is shown now.
    share: f32,
    // Another number at every picture.
    turn: u32,
    // Twice the number of a pair of probes, and 1 more for one that then shows all it knows. The highest bit
    // for one that has heard of nothing: what it learns is chance for the most part, and it creeps there.
    // Then the 11 bits below that say in how many pictures.
    pairs: array<u32>,
};

@group(0) @binding(18) var<storage, read> probe_due: ProbeDue;
// What every probe shows: its two pictures of light, and its mean, four half floats each.
@group(0) @binding(19) var<storage, read_write> probe_has: array<vec2<u32>>;
@group(0) @binding(26) var probe_texture: texture_storage_2d<rgba16float, write>;

const PROBE_LIGHT_SIDE: u32 = u32(PROBE_LIGHT_TEXELS);
const PROBE_HELD_LIGHT: u32 = 2u * PROBE_LIGHT_SIDE * PROBE_LIGHT_SIDE + 1u;
const PROBE_HELD: u32 = PROBE_HELD_LIGHT + LAMP_NUMBERS / 4u;
// What light that creeps changes by at least in a picture, as a part of itself: at 60 pictures a second light
// that is a tenth off goes over by 1 or 2 of 255 in a second.
const PROBE_CREEPS: f32 = 2.0e-4;
// The part of the difference for one that may have another light, though nothing told it so. All at once a door's
// leaf jumped by 20 of 255, where a few rounds in a row had met the light behind it or had not.
const PROBE_MAY_BE: f32 = 1.0 / 48.0;

// One texel of a probe's goes on from what the word at `held` has to what is `learned`. What is `dealt` says which way it is rounded.
fn probe_show(held: u32, dealt: u32, learned: vec4<f32>, shown: vec2<i32>, state: f32, share: f32, creeps: f32, is_light: bool) {
    var light = learned * vec4<f32>(vec3<f32>(select(1.0, -1.0 - state, is_light)), 1.0);
    if (state > 0.0 || state <= -32.0) {
        // One that grows goes over to as much of it as it is sure of.
        let aim = learned * vec4<f32>(vec3<f32>(select(1.0, -2.0 - state / 16.0, is_light && state < 0.0)), 1.0);
        let before = vec4<f32>(unpack2x16float(probe_has[held].x), unpack2x16float(probe_has[held].y));
        let far = abs(aim.rgb - before.rgb);
        let part = PROBE_CREEPS * max(max(before.r, before.g), before.b) / max(max(max(far.r, far.g), far.b), 1.0e-9);
        // Steps as small as these would be rounded away.
        light = probe_rounded(mix(before, aim, select(share, min(share, max(part, creeps)), creeps > 0.0)), probe_hash(dealt + probe_hash(probe_due.turn)));
    }
    probe_has[held] = vec2<u32>(pack2x16float(light.xy), pack2x16float(light.zw));
    textureStore(probe_texture, shown, light);
}

// A pair of probes: the two pictures of light of each.
@compute @workgroup_size(7, 7, 4)
fn show_probes(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_id) texel: vec3<u32>) {
    let due = probe_due.pairs[group.x];
    let probe = ((due & 0xfffffu) >> 1u) * 2u + (texel.z & 1u);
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
    // Even steps to the last picture: at its end nothing is left to come all at once.
    let least = 1.0 / f32(max((due >> 20u) & 0x7ffu, 1u));
    let creeps = select(0.0, select(least, max(least, PROBE_MAY_BE), fract(state) > 0.0), (due >> 31u) != 0u && state > 0.0 && fract(state) < 0.5);
    let first = vec2<i32>(probe_light_corner(slot, level)) + vec2<i32>(texel.xy) + vec2<i32>(0, i32(below) * i32(probe_shine_below()));
    let held = probe * PROBE_HELD;
    let dealt = probe * PROBE_HELD_LIGHT;
    let place = (below * PROBE_LIGHT_SIDE + texel.y) * PROBE_LIGHT_SIDE + texel.x;
    probe_show(held + place, dealt + place, textureLoad(probe_known, first - vec2<i32>(0, i32(probe_light_top())), 0), first, state, share, creeps, true);
    if (texel.x + texel.y + below == 0u) {
        probe_show(held + PROBE_HELD_LIGHT - 1u, dealt + PROBE_HELD_LIGHT - 1u, vec4<f32>(textureLoad(probe_known, mean, 0).rgb, 1.0), vec2<i32>(probe_mean_texel(slot, level)), state, share, creeps, true);
    }
    if (texel.x < LAMP_NUMBERS / 4u && texel.y == 0u && below == 1u) {
        // And beside it how much of each lamp's light gets round to there, four of them in a texel.
        let beside = vec2<i32>(i32((texel.x + 1u) * size.x * size.y), 0);
        probe_show(held + PROBE_HELD_LIGHT + texel.x, ~(held + texel.x), textureLoad(probe_known, mean + beside, 0), vec2<i32>(probe_mean_texel(slot, level)) + beside, state, share, creeps, false);
    }
}
