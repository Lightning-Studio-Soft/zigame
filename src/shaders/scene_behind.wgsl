// The picture behind glass (docs/RENDERING.md -> "Surface layers"): the frame's
// opaque half, then each level half the one before it, for glass rougher than
// a pane. One full-screen triangle a level (`gpu/layered_pipeline.zig`).

@group(0) @binding(0) var behind_source: texture_2d<f32>;
@group(0) @binding(1) var behind_source_sampler: sampler;

@vertex
fn vs_behind(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    let corner = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u));
    return vec4<f32>(corner * 2.0 - 1.0, 0.0, 1.0);
}

/// The frame as it is.
@fragment
fn fs_behind_copy(@builtin(position) at: vec4<f32>) -> @location(0) vec4<f32> {
    return vec4<f32>(textureLoad(behind_source, vec2<i32>(at.xy), 0).rgb, 1.0);
}

/// A frame with no post-processing is drawn as the screen shows it, tone-mapped
/// and encoded: back to the light it was. What glass lets through unchanged is
/// then the pixel that was there, once the glass is tone-mapped in its turn.
@fragment
fn fs_behind_decode(@builtin(position) at: vec4<f32>) -> @location(0) vec4<f32> {
    let shown = pow(saturate(textureLoad(behind_source, vec2<i32>(at.xy), 0).rgb), vec3<f32>(2.2));
    // `aces_filmic` (tonemap.wgsl) solved for its input; 1 is what 7.2 gives.
    let a = 2.51 - 2.43 * shown;
    let b = 0.03 - 0.59 * shown;
    return vec4<f32>((sqrt(b * b + 0.56 * a * shown) - b) / (2.0 * a), 1.0);
}

/// The finished frame, onto the target it would have been drawn on.
@fragment
fn fs_behind_show(@builtin(position) at: vec4<f32>) -> @location(0) vec4<f32> {
    return textureLoad(behind_source, vec2<i32>(at.xy), 0);
}

/// Half the size, each pixel four soft reads of the level above: twice as wide
/// as a box, so a rough pane shows no squares.
@fragment
fn fs_behind_halve(@builtin(position) at: vec4<f32>) -> @location(0) vec4<f32> {
    let texel = 1.0 / vec2<f32>(textureDimensions(behind_source));
    let uv = at.xy * 2.0 * texel;
    var sum = vec3<f32>(0.0);
    for (var i: u32 = 0u; i < 4u; i = i + 1u) {
        let side = vec2<f32>(f32(i & 1u), f32(i >> 1u)) * 2.0 - 1.0;
        sum = sum + textureSampleLevel(behind_source, behind_source_sampler, uv + side * texel, 0.0).rgb;
    }
    return vec4<f32>(sum * 0.25, 1.0);
}
