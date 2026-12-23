// Motion vectors as zigame 1.0 drew them (docs/RENDERING.md -> "Screen-space
// effects" -> "Motion vectors", `gpu/mesh_velocity.zig`), for a project without
// a `rendering.resolution` block: every opaque mesh drawn again, depth-tested
// against itself, writing how far each pixel moved on screen since the last
// frame: this frame's and the last frame's model matrix, each through its own
// (unjittered) camera. `.xy` is the move in uv (this frame minus the last), `.a`
// 1 where a mesh wrote (0 elsewhere: the screen-space effects then take the
// camera's motion from the depth buffer).

struct VelocityUniforms {
    view_proj: mat4x4<f32>,
    previous_view_proj: mat4x4<f32>,
};

@group(0) @binding(0) var<uniform> motion: VelocityUniforms;

struct VelocityIn {
    @location(0) position: vec3<f32>,
    @location(1) model_c0: vec4<f32>,
    @location(2) model_c1: vec4<f32>,
    @location(3) model_c2: vec4<f32>,
    @location(4) model_c3: vec4<f32>,
    @location(5) previous_c0: vec4<f32>,
    @location(6) previous_c1: vec4<f32>,
    @location(7) previous_c2: vec4<f32>,
    @location(8) previous_c3: vec4<f32>,
    // .x packs receive-shadows with the occluder fade (gpu/occluder_fade.zig).
    @location(9) flags: vec4<f32>,
};

struct VelocityOut {
    @builtin(position) @invariant clip_position: vec4<f32>,
    @location(0) current: vec4<f32>,
    @location(1) previous: vec4<f32>,
    // The share of pixels the occluder fade removes (0 = none).
    @location(2) @interpolate(flat) fade: f32,
};

@vertex
fn vs_velocity(in: VelocityIn) -> VelocityOut {
    let model = mat4x4<f32>(in.model_c0, in.model_c1, in.model_c2, in.model_c3);
    let previous_model = mat4x4<f32>(in.previous_c0, in.previous_c1, in.previous_c2, in.previous_c3);
    let local = vec4<f32>(in.position, 1.0);
    var out: VelocityOut;
    out.current = motion.view_proj * (model * local);
    out.previous = motion.previous_view_proj * (previous_model * local);
    out.clip_position = out.current;
    let bits = u32(max(in.flags.x, 0.0) + 0.5);
    out.fade = f32((bits >> 1u) & 255u) / 255.0;
    // Bit 13: the other pixels of the screen door (a detail level coming in).
    if ((bits & 8192u) != 0u) {
        out.fade = -out.fade;
    }
    return out;
}

@fragment
fn fs_velocity(in: VelocityOut) -> @location(0) vec4<f32> {
    // A faded mesh moves only the pixels the main pass drew of it (the
    // same 4x4 screen door as `scene_uniforms.wgsl`'s); through the holes,
    // what is behind keeps its own motion.
    if (in.fade != 0.0) {
        var bayer = array<u32, 16>(0u, 8u, 2u, 10u, 12u, 4u, 14u, 6u, 3u, 11u, 1u, 9u, 15u, 7u, 13u, 5u);
        let x = u32(max(in.clip_position.x, 0.0)) & 3u;
        let y = u32(max(in.clip_position.y, 0.0)) & 3u;
        let threshold = (f32(bayer[y * 4u + x]) + 0.5) / 16.0;
        if ((in.fade > 0.0 && threshold < in.fade) || (in.fade < 0.0 && threshold >= 1.0 + in.fade)) {
            discard;
        }
    }
    let current = in.current.xy / in.current.w;
    let previous = in.previous.xy / in.previous.w;
    // NDC to uv: x right, y DOWN.
    let moved = (current - previous) * vec2<f32>(0.5, -0.5);
    return vec4<f32>(moved, 0.0, 1.0);
}
