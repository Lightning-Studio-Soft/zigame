// The motion vectors' shared part (docs/RENDERING.md -> "Screen-space
// effects" -> "Motion vectors", `gpu/velocity_pass.zig`): how far each pixel
// of what moved BY ITSELF — a body, a limb, a wave, a unit of a crowd — went on
// screen since the last frame, in uv (this frame minus the last). Nothing else
// is drawn: what stood still moves with the camera, which the effects work out
// from the depth buffer.
//
// The vertex stages (`velocity_mesh.wgsl`, `velocity_crowd.wgsl`) place each
// mesh with the main pass's own matrix, and the fragment stage keeps a pixel
// only where the main pass's depth is this very surface's. So whatever the
// main pass left out — what something else hides, a cutout's holes, a fade's
// screen door, a card's empty corners — is left out here too, with no second
// depth buffer and no look at the material. A sprite has no depth to look for,
// and a stage of its own (`velocity_sprite.wgsl`).

struct VelocityUniforms {
    // The camera the main pass drew with (the frame's jitter in it): where the
    // pixels are.
    raster: mat4x4<f32>,
    // This frame's camera and the last one's, without jitter: what the motion
    // is measured between.
    now: mat4x4<f32>,
    before: mat4x4<f32>,
    // .x this frame's clock, .y the last frame's; .zw the picture's size.
    clocks: vec4<f32>,
    // Where the camera is, and where it was; one without perspective is a way to it
    // and no place, with .w at 0 (`eyeOf` in `math/vec.zig`).
    eye: vec4<f32>,
    eye_before: vec4<f32>,
};

@group(0) @binding(0) var<uniform> motion: VelocityUniforms;
@group(0) @binding(1) var scene_depth: texture_depth_2d;

struct VelocityOut {
    @builtin(position) @invariant clip_position: vec4<f32>,
    // Clip-space x, y and w of the point, on this frame and on the last.
    @location(0) now: vec3<f32>,
    @location(1) before: vec3<f32>,
};

// A point at `world` that was at `world_before` on the last frame.
fn velocity_out(world: vec4<f32>, world_before: vec4<f32>) -> VelocityOut {
    var out: VelocityOut;
    out.clip_position = motion.raster * world;
    out.now = (motion.now * world).xyw;
    out.before = (motion.before * world_before).xyw;
    return out;
}

// How far two depths of one surface can stray: the main pass's shader and this
// one's may round a vertex differently, which moves the depth by a sliver of
// what it changes across a pixel, and by a few of its own last digits.
const DEPTH_SLIVER: f32 = 0.1;
const DEPTH_DIGITS: f32 = 1e-6;

// The furthest a motion says it went, in pictures: further is off the picture.
const MOTION_FURTHEST: f32 = 4.0;

fn visible_velocity(in: VelocityOut) -> vec2<f32> {
    let slope = fwidth(in.clip_position.z);
    let seen = textureLoad(scene_depth, vec2<i32>(in.clip_position.xy), 0);
    if (abs(in.clip_position.z - seen) > slope * DEPTH_SLIVER + DEPTH_DIGITS) {
        discard;
    }
    return as_kept(motion_between(in.now, in.before), false);
}

@fragment
fn fs_velocity(in: VelocityOut) -> @location(0) vec2<f32> {
    return visible_velocity(in);
}

// A motion as the target keeps it, in halves. The last digit of x, a thousandth of how
// far the thing went, says whether it shows something else here than it did
// (`velocity_sprite.wgsl`; `turned_there` of `temporal.wgsl` reads it).
fn as_kept(moved: vec2<f32>, turned: bool) -> vec2<f32> {
    let digits = pack2x16float(moved) & 0xfffffffeu;
    // Smaller than a half can be with all of its digits, and a device may write 0.
    let tiny = (digits & 0x7c00u) == 0u;
    let marked = select(digits | 1u, (digits & 0xffff0000u) | 0x0401u, tiny);
    return unpack2x16float(select(digits, marked, turned));
}

// How far a point went on screen, in uv, from its clip-space x, y and w.
fn motion_between(now: vec3<f32>, before: vec3<f32>) -> vec2<f32> {
    // Behind the camera on the last frame: from nowhere on that picture.
    if (before.z <= 0.0) {
        return vec2<f32>(MOTION_FURTHEST);
    }
    // NDC to uv: x right, y DOWN.
    let moved = (now.xy / now.z - before.xy / before.z) * vec2<f32>(0.5, -0.5);
    return clamp(moved, vec2<f32>(-MOTION_FURTHEST), vec2<f32>(MOTION_FURTHEST));
}
