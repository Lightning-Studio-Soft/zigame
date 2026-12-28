// How far one can see in each column of the air's cells (gpu/air_seen.zig, docs/RENDERING.md → "Air that light
// shines through"), by the depth of what hides the rest in this very frame. A cell behind all of that is seen by
// nobody, and `air.wgsl` spares it the question which share of it the sun reaches.

@group(0) @binding(0) var hiders_depth: texture_depth_2d;
@group(0) @binding(1) var texels: sampler;
@group(0) @binding(2) var farthest_out: texture_storage_2d<r32float, write>;

/// The farthest one sees in each column: 1 where nothing hides anything.
@compute @workgroup_size(8, 8)
fn cs_farthest(@builtin(global_invocation_id) column: vec3<u32>) {
    let columns = textureDimensions(farthest_out);
    if (any(column.xy >= columns)) {
        return;
    }
    let size = textureDimensions(hiders_depth);
    let from_texel = column.xy * size / columns;
    let to_texel = min(((column.xy + 1u) * size + columns - 1u) / columns, size);
    var farthest = 0.0;
    // Four texels a read.
    for (var y = from_texel.y; y < to_texel.y; y = y + 2u) {
        for (var x = from_texel.x; x < to_texel.x; x = x + 2u) {
            let four = textureGather(hiders_depth, texels, vec2<f32>(vec2<u32>(x, y) + 1u) / vec2<f32>(size));
            farthest = max(farthest, max(max(four.x, four.y), max(four.z, four.w)));
        }
    }
    textureStore(farthest_out, column.xy, vec4<f32>(farthest, 0.0, 0.0, 0.0));
}

@group(0) @binding(3) var farthest: texture_2d<f32>;
@group(0) @binding(4) var around_out: texture_storage_2d<r32float, write>;

/// The same with the columns beside each: a pixel mixes the air of those with its own.
@compute @workgroup_size(8, 8)
fn cs_around(@builtin(global_invocation_id) column: vec3<u32>) {
    let last = vec2<i32>(textureDimensions(farthest)) - 1;
    let here = vec2<i32>(column.xy);
    if (any(here > last)) {
        return;
    }
    var most = 0.0;
    for (var index = 0; index < 9; index = index + 1) {
        let beside = clamp(here + vec2<i32>(index % 3, index / 3) - 1, vec2<i32>(0), last);
        most = max(most, textureLoad(farthest, beside, 0).x);
    }
    textureStore(around_out, here, vec4<f32>(most, 0.0, 0.0, 0.0));
}
