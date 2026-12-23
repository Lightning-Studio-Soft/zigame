// A player's own change of the picture's colours (docs/CONTROLS.md → "Colours",
// `gpu/color_pass.zig`): one full-screen triangle over a finished frame of
// RGBA8Unorm. Every fragment reads its own texel, so nothing is blurred.

struct Change {
    // Each row makes one channel: its share of the red, green and blue that
    // go in, and a constant, in linear light (`runtime/color_vision.zig`).
    red: vec4<f32>,
    green: vec4<f32>,
    blue: vec4<f32>,
}

@group(0) @binding(0) var frame: texture_2d<f32>;
@group(0) @binding(1) var<uniform> change: Change;

@vertex
fn vs_main(@builtin(vertex_index) vertex_index: u32) -> @builtin(position) vec4<f32> {
    let x = f32((vertex_index << 1u) & 2u);
    let y = f32(vertex_index & 2u);
    return vec4<f32>(x * 2.0 - 1.0, 1.0 - y * 2.0, 0.0, 1.0);
}

fn to_light(encoded: vec3<f32>) -> vec3<f32> {
    let low = encoded / 12.92;
    let high = pow((encoded + vec3<f32>(0.055)) / 1.055, vec3<f32>(2.4));
    return select(high, low, encoded <= vec3<f32>(0.04045));
}

fn to_screen(light: vec3<f32>) -> vec3<f32> {
    let low = light * 12.92;
    let high = 1.055 * pow(light, vec3<f32>(1.0 / 2.4)) - vec3<f32>(0.055);
    return select(high, low, light <= vec3<f32>(0.0031308));
}

@fragment
fn fs_change(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let texel = textureLoad(frame, vec2<i32>(position.xy), 0);
    let light = vec4<f32>(to_light(texel.rgb), 1.0);
    let changed = vec3<f32>(dot(change.red, light), dot(change.green, light), dot(change.blue, light));
    return vec4<f32>(to_screen(clamp(changed, vec3<f32>(0.0), vec3<f32>(1.0))), texel.a);
}

// The changed picture back to where the frame was, byte for byte.
@fragment
fn fs_copy(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    return textureLoad(frame, vec2<i32>(position.xy), 0);
}
