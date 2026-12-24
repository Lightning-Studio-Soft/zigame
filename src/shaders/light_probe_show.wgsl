// What the light probes have learned goes over into what is shown, a share of the
// difference at every picture (docs/RENDERING.md -> "Bounced light"): the probes learn by
// turns, from few rays each, and all of them change together here. The pass draws over
// the part of the probes' texture that is light; the share is its blend constant.
//
// Concatenated after `light_probes.wgsl`.

// The learned light: the rows of the texture's two pictures of light as they lie there,
// from the top, and below them one texel a probe, its mean light and in alpha 0 when it
// knows nothing, and less for one that has just begun: there nothing was shown before. As
// far as those around it have come, so much of its light it begins with, which is how much
// less than -1 that is.
@group(0) @binding(17) var probe_known: texture_2d<f32>;

struct ProbeShown {
    @builtin(position) position: vec4<f32>,
    // From a texel shown to the one it was learned in.
    @location(0) @interpolate(flat) back: vec2<i32>,
    @location(1) @interpolate(flat) part: f32,
};

// The corners of a probe's three squares: its two pictures of light, and its mean.
fn probe_shown(corner: u32, probe: u32, young: bool) -> ProbeShown {
    let size = vec3<u32>(env.probe_size.xyz);
    let slot = vec3<f32>(vec3<u32>(probe % size.x, probe / size.x % size.y, probe / (size.x * size.y) % size.z));
    let level = probe / (size.x * size.y * size.z);
    let row = slot.z + env.probe_size.z * f32(level);
    let light_rows = 2.0 * probe_shine_below();
    let learned = vec2<f32>(slot.x + env.probe_size.x * slot.y, light_rows + row);
    let state = textureLoad(probe_known, vec2<i32>(learned), 0).a;
    var first = probe_mean_texel(slot, level);
    var sides = 1.0;
    var back = learned - first;
    if (corner < 12u) {
        first = probe_light_corner(slot, level) + vec2<f32>(0.0, f32(corner / 6u) * probe_shine_below());
        sides = PROBE_LIGHT_TEXELS;
        back = vec2<f32>(0.0, -probe_light_top());
    }
    // Two triangles; none for a probe that knows nothing, or is the other pass's.
    let turn = corner % 6u;
    var across = vec2<f32>(f32(turn == 1u || turn == 2u || turn == 4u), f32(turn == 2u || turn == 4u || turn == 5u));
    if (state == 0.0 || (state < 0.0) != young) {
        across = vec2<f32>(0.0);
    }
    let place = (first + across * sides) * env.probe_flags.yz;
    return ProbeShown(vec4<f32>(place.x * 2.0 - 1.0, 1.0 - place.y * 2.0, 0.0, 1.0), vec2<i32>(back), select(1.0, -1.0 - state, young));
}

@vertex
fn vs_probe_goes_on(@builtin(vertex_index) corner: u32, @builtin(instance_index) probe: u32) -> ProbeShown {
    return probe_shown(corner, probe, false);
}

@vertex
fn vs_probe_begins(@builtin(vertex_index) corner: u32, @builtin(instance_index) probe: u32) -> ProbeShown {
    return probe_shown(corner, probe, true);
}

@fragment
fn fs_probe_shown(in: ProbeShown) -> @location(0) vec4<f32> {
    return textureLoad(probe_known, vec2<i32>(in.position.xy) + in.back, 0) * vec4<f32>(vec3<f32>(in.part), 1.0);
}
