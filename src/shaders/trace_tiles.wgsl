// A small copy of a material's picture, for rays to read (`gpu/trace_tiles.zig`).

struct Bake {
    // The copy's first texel, the layer it is in and texels along its side.
    corner: vec2<u32>,
    layer: u32,
    size: u32,
    // The level of the source whose texels are about a quarter of the copy's.
    level: f32,
    spare_a: f32,
    spare_b: f32,
    spare_c: f32,
};

@group(0) @binding(0) var source: texture_2d<f32>;
@group(0) @binding(1) var source_sampler: sampler;
@group(0) @binding(2) var<uniform> bake: Bake;
@group(0) @binding(3) var tiles: texture_storage_2d_array<rgba8unorm, write>;

// Samples along each side of a texel.
const TAPS: u32 = 4u;

@compute @workgroup_size(8, 8)
fn cs_main(@builtin(global_invocation_id) id: vec3<u32>) {
    if (any(id.xy >= vec2<u32>(bake.size))) {
        return;
    }
    // Colour counts by how much of it there is: the black around a leaf is no
    // part of the leaf.
    var there = vec3<f32>(0.0);
    var plain = vec3<f32>(0.0);
    var alpha = 0.0;
    for (var tap = 0u; tap < TAPS * TAPS; tap += 1u) {
        let inside = (vec2<f32>(f32(tap % TAPS), f32(tap / TAPS)) + 0.5) / f32(TAPS);
        let texel = textureSampleLevel(source, source_sampler, (vec2<f32>(id.xy) + inside) / f32(bake.size), bake.level);
        there += texel.rgb * texel.a;
        plain += texel.rgb;
        alpha += texel.a;
    }
    let taps = f32(TAPS * TAPS);
    let colour = select(plain / taps, there / max(alpha, 1.0e-4), alpha > 0.01 * taps);
    // The root keeps the dark end of a colour in eight bits; `trace_tile` squares it.
    textureStore(tiles, bake.corner + id.xy, bake.layer, vec4<f32>(sqrt(clamp(colour, vec3<f32>(0.0), vec3<f32>(1.0))), alpha / taps));
}
