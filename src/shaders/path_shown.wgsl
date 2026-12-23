// The path-traced picture over what the opaque pass drew (docs/RENDERING.md ->
// "Path tracing"): one full-screen triangle that averages the sums
// `path_tracer.wgsl` left. Concatenated after `tonemap.wgsl`; the target blends
// premultiplied, so a pixel nothing was summed for keeps what was drawn.

struct ShownFrame {
    // The camera's view-projection, undone for places measured from the camera.
    to_world: mat4x4<f32>,
    size: vec2<u32>,
    first_row: u32,
    samples: u32,
};

@group(0) @binding(0) var<uniform> shown_frame: ShownFrame;
@group(0) @binding(1) var<storage, read> shown_sums: array<vec4<f32>>;
@group(0) @binding(2) var<storage, read> shown_depths: array<f32>;
@group(0) @binding(3) var drawn_depth: texture_depth_2d;

@vertex
fn vs_shown(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    return vec4<f32>(f32((index << 1u) & 2u) * 2.0 - 1.0, f32(index & 2u) * 2.0 - 1.0, 0.0, 1.0);
}

// The light a pixel gets, and how much of the pixel it covers.
fn shown(position: vec4<f32>) -> vec4<f32> {
    let pixel = vec2<u32>(position.xy);
    let slot = (pixel.y - shown_frame.first_row) * shown_frame.size.x + pixel.x;
    // What the rays know nothing of (a crowd) stands before what they met.
    let depth = textureLoad(drawn_depth, vec2<i32>(pixel), 0);
    let across = position.xy / vec2<f32>(shown_frame.size) * 2.0 - 1.0;
    let near = shown_frame.to_world * vec4<f32>(across.x, -across.y, 0.0, 1.0);
    let drawn = shown_frame.to_world * vec4<f32>(across.x, -across.y, depth, 1.0);
    let away = distance(near.xyz / near.w, drawn.xyz / drawn.w);
    if (depth < 1.0 && away < shown_depths[slot] * 0.98 - 0.05) {
        return vec4<f32>(0.0);
    }
    let sum = shown_sums[slot];
    if (sum.w <= 0.0) {
        return vec4<f32>(0.0);
    }
    return vec4<f32>(sum.rgb / sum.w, sum.w / f32(shown_frame.samples));
}

@fragment
fn fs_shown(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let seen = shown(position);
    return vec4<f32>(pow(aces_filmic(seen.rgb), vec3<f32>(1.0 / 2.2)) * seen.a, seen.a);
}

@fragment
fn fs_shown_hdr(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let seen = shown(position);
    return vec4<f32>(seen.rgb * seen.a, seen.a);
}
