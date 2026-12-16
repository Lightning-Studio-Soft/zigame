// The present pass (docs/RENDERING.md → "The swapchain"): one full-screen
// triangle that copies a finished frame — drawn offscreen in RGBA8Unorm,
// display-referred — into a swapchain whose format the frame's pipelines were
// not built for (`gpu/surface_present.zig`, `gpu/surface_format.zig`).
//
// The frame and the swapchain are the same size, so each fragment reads its
// own texel with `textureLoad` — no sampler, no filtering, nothing blurred.
// Writing a unorm value back out through a float is exact, so a BGRA8Unorm
// swapchain holds the frame's bytes with red and blue swapped and nothing else.

@group(0) @binding(0) var frame: texture_2d<f32>;

@vertex
fn vs_main(@builtin(vertex_index) vertex_index: u32) -> @builtin(position) vec4<f32> {
    // (0,0), (2,0), (0,2) for vertex_index 0,1,2: clipped to the screen, one
    // full-screen quad with no diagonal seam.
    let x = f32((vertex_index << 1u) & 2u);
    let y = f32(vertex_index & 2u);
    return vec4<f32>(x * 2.0 - 1.0, 1.0 - y * 2.0, 0.0, 1.0);
}

// A non-sRGB swapchain (BGRA8Unorm, or anything that is not sRGB): as it is.
@fragment
fn fs_copy(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    return textureLoad(frame, vec2<i32>(position.xy), 0);
}

// The IEC 61966-2-1 decode, exactly the inverse of what the hardware applies
// when it writes an sRGB attachment.
fn srgb_to_linear(encoded: vec3<f32>) -> vec3<f32> {
    let low = encoded / 12.92;
    let high = pow((encoded + vec3<f32>(0.055)) / 1.055, vec3<f32>(2.4));
    return select(high, low, encoded <= vec3<f32>(0.04045));
}

// An sRGB-only swapchain: the frame already holds display-referred values, and
// the attachment encodes on write — so decode first, or every colour is
// gamma'd twice and the picture washes out.
@fragment
fn fs_decode(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let texel = textureLoad(frame, vec2<i32>(position.xy), 0);
    return vec4<f32>(srgb_to_linear(texel.rgb), texel.a);
}
