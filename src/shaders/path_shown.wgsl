// The path-traced picture over what the opaque pass drew (docs/RENDERING.md ->
// "Path tracing"): one full-screen triangle that averages the sums
// `path_tracer.wgsl` left, with this render's own sky behind them and its air
// before them. Concatenated after `sky_air.wgsl` (bind group 1, the panorama); the
// target blends premultiplied, so a pixel nothing was summed for keeps what was
// drawn. Filled by `gpu/path_tracer.zig`.

struct ShownFrame {
    // The camera's view-projection, undone for places measured from the camera.
    to_world: mat4x4<f32>,
    size: vec2<u32>,
    first_row: u32,
    samples: u32,
};

@group(0) @binding(20) var<uniform> shown_frame: ShownFrame;
@group(0) @binding(21) var<storage, read> shown_sums: array<vec4<f32>>;
// `path_seen`.
@group(0) @binding(22) var<storage, read> shown_seen: array<vec4<f32>>;
@group(0) @binding(23) var drawn_depth: texture_depth_2d;

@vertex
fn vs_shown(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    return vec4<f32>(f32((index << 1u) & 2u) * 2.0 - 1.0, f32(index & 2u) * 2.0 - 1.0, 0.0, 1.0);
}

// Where the pixel's ray is at `depth`, measured from the camera.
fn shown_place(across: vec2<f32>, depth: f32) -> vec3<f32> {
    let place = shown_frame.to_world * vec4<f32>(across.x, -across.y, depth, 1.0);
    return place.xyz / place.w;
}

// The light a pixel gets, and how much of the pixel it covers.
fn shown(position: vec4<f32>) -> vec4<f32> {
    let across = position.xy / vec2<f32>(shown_frame.size) * 2.0 - 1.0;
    // First of all: it asks the pixels beside this one how much further they look.
    let sky = sky_through_air(vec2<f32>(across.x, -across.y));
    let pixel = vec2<u32>(position.xy);
    let slot = (pixel.y - shown_frame.first_row) * shown_frame.size.x + pixel.x;
    let seen = shown_seen[slot];
    let near = shown_place(across, 0.0);
    // What the rays know nothing of (a crowd) stands before what they met.
    let depth = textureLoad(drawn_depth, vec2<i32>(pixel), 0);
    if (depth < 1.0 && distance(near, shown_place(across, depth)) < seen.x * 0.98 - 0.05) {
        return vec4<f32>(0.0);
    }
    let sum = shown_sums[slot];
    let covered = sum.w + seen.y;
    if (covered <= 0.0) {
        return vec4<f32>(0.0);
    }
    var light = vec3<f32>(0.0);
    if (sum.w > 0.0) {
        let along = normalize(shown_place(across, 1.0) - near);
        light = air_over(sum.rgb / sum.w, scene.camera_pos + near + along * (seen.z / sum.w)) * sum.w;
    }
    // A scene without a sky has no light to give here, not even none.
    if (seen.y > 0.0) {
        light += sky * seen.y;
    }
    return vec4<f32>(light / covered, covered / f32(shown_frame.samples));
}

@fragment
fn fs_shown(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let seen = shown(position);
    let color = pow(aces_filmic(seen.rgb), vec3<f32>(1.0 / 2.2));
    return vec4<f32>(air_smooth(color, position) * seen.a, seen.a);
}

@fragment
fn fs_shown_hdr(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let seen = shown(position);
    return vec4<f32>(seen.rgb * seen.a, seen.a);
}
