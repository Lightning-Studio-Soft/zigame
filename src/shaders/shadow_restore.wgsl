// The casters that stand still, put back where a moving one was (docs/RENDERING.md → "Kept shadow
// maps"): one layer of the back, texel for texel. A copy command takes whole layers of a depth texture or
// nothing.

@group(0) @binding(0) var back: texture_depth_2d;

@vertex
fn vs_restore(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    let corner = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u));
    return vec4<f32>(corner * 2.0 - 1.0, 1.0, 1.0);
}

@fragment
fn fs_restore(@builtin(position) at: vec4<f32>) -> @builtin(frag_depth) f32 {
    return textureLoad(back, vec2<i32>(at.xy), 0);
}
