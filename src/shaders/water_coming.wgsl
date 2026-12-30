// A picture as it was before water one sees into came into it (docs/RENDERING.md ->
// "Spikes"): kept, and laid over the ones that have it, less of it every time
// (`gpu/water_coming.zig`).

@group(0) @binding(0) var before: texture_2d<f32>;

@vertex
fn vs_before(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    let corner = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u));
    return vec4<f32>(corner * 2.0 - 1.0, 0.0, 1.0);
}

@fragment
fn fs_before(@builtin(position) at: vec4<f32>) -> @location(0) vec4<f32> {
    return vec4<f32>(textureLoad(before, vec2<i32>(at.xy), 0).rgb, 1.0);
}
