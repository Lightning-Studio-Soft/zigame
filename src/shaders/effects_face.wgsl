// The whole picture's surfaces, as `effects_facing.wgsl` in front says.

@group(0) @binding(0) var<uniform> look: Look;
@group(0) @binding(1) var depth_map: texture_depth_2d;

@fragment
fn fs_face(@builtin(position) at: vec4<f32>) -> @location(0) vec4<f32> {
    let pixel = vec2<i32>(at.xy);
    return facing_of(flat_at(pixel), pixel);
}
