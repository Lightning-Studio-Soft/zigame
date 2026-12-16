// The editor overlay pass (gpu/overlay_pipeline.zig):
// world-space lines and triangles with a per-vertex colour, drawn
// after post-processing and before the HUD.
//
// Colours arrive DISPLAY-referred — the target already holds tone-mapped,
// gamma-encoded pixels by the time this pass runs, and nothing here converts —
// so a theme colour lands as itself.

struct OverlayUniforms {
    // zmath row-major memory, which WGSL reads as a column-major mat4x4 used as
    // `M * p` (docs/RENDERING.md → "Traps": no transpose on upload).
    view_proj: mat4x4<f32>,
};

@group(0) @binding(0) var<uniform> overlay: OverlayUniforms;
@group(1) @binding(0) var scene_depth: texture_depth_2d;

struct VertexIn {
    @location(0) position: vec3<f32>,
    @location(1) color: vec4<f32>,
};

struct VertexOut {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) color: vec4<f32>,
};

@vertex
fn vs_main(input: VertexIn) -> VertexOut {
    var out: VertexOut;
    out.clip_position = overlay.view_proj * vec4<f32>(input.position, 1.0);
    out.color = input.color;
    return out;
}

// The part of the overlay in front of the scene: exactly the colour asked for.
@fragment
fn fs_main(input: VertexOut) -> @location(0) vec4<f32> {
    if (input.clip_position.z > textureLoad(scene_depth, vec2<i32>(input.clip_position.xy), 0)) {
        discard;
    }
    return input.color;
}

// How much of a handle survives behind geometry. Enough to read the shape of a
// gizmo whose object is in front of it, faint enough never to be mistaken for
// the visible part.
const occluded_alpha: f32 = 0.28;

// The hidden pass samples the single-sample scene depth while rasterizing
// into the overlay's four-sample colour target. Equal depth belongs to the
// visible pass, so there is no crack between the two classifications.
@fragment
fn fs_occluded(input: VertexOut) -> @location(0) vec4<f32> {
    if (input.clip_position.z <= textureLoad(scene_depth, vec2<i32>(input.clip_position.xy), 0)) {
        discard;
    }
    return vec4<f32>(input.color.rgb, input.color.a * occluded_alpha);
}
