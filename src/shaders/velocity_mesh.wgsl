// The motion vectors' mesh stages (concatenated after `velocity.wgsl`): a mesh
// whose matrix moved, whose shape changed (a morph, cloth, water) or whose
// skeleton did, and the outline hull around any of them. Each vertex goes
// through this frame's numbers and the last frame's.

struct MovedIn {
    @location(0) position: vec3<f32>,
    // The same vertex on the last frame: out of another buffer for a mesh that
    // changed shape, the same one for the rest.
    @location(1) position_before: vec3<f32>,
    @location(2) model_c0: vec4<f32>,
    @location(3) model_c1: vec4<f32>,
    @location(4) model_c2: vec4<f32>,
    @location(5) model_c3: vec4<f32>,
    @location(6) before_c0: vec4<f32>,
    @location(7) before_c1: vec4<f32>,
    @location(8) before_c2: vec4<f32>,
    @location(9) before_c3: vec4<f32>,
};

struct SkinIn {
    @location(11) joints: vec4<u32>,
    @location(12) weights: vec4<f32>,
};

struct HullIn {
    // `outline.wgsl`'s numbers: width in pixels at 1080p, 1 with real vertex
    // colours, 1 when their alpha scales the width.
    @location(10) outline: vec4<f32>,
    @location(13) normal: vec3<f32>,
    @location(14) color: vec4<f32>,
};

// The joints of this frame and of the last, each with its draw's offset.
@group(1) @binding(0) var<storage, read> joints_now: array<mat4x4<f32>>;
@group(2) @binding(0) var<storage, read> joints_before: array<mat4x4<f32>>;

fn skin_now(in: SkinIn) -> mat4x4<f32> {
    return joints_now[in.joints.x] * in.weights.x
        + joints_now[in.joints.y] * in.weights.y
        + joints_now[in.joints.z] * in.weights.z
        + joints_now[in.joints.w] * in.weights.w;
}

fn skin_before(in: SkinIn) -> mat4x4<f32> {
    return joints_before[in.joints.x] * in.weights.x
        + joints_before[in.joints.y] * in.weights.y
        + joints_before[in.joints.z] * in.weights.z
        + joints_before[in.joints.w] * in.weights.w;
}

fn model_now(in: MovedIn) -> mat4x4<f32> {
    return mat4x4<f32>(in.model_c0, in.model_c1, in.model_c2, in.model_c3);
}

fn model_before(in: MovedIn) -> mat4x4<f32> {
    return mat4x4<f32>(in.before_c0, in.before_c1, in.before_c2, in.before_c3);
}

fn moved(in: MovedIn) -> VelocityOut {
    return velocity_out(model_now(in) * vec4<f32>(in.position, 1.0), model_before(in) * vec4<f32>(in.position_before, 1.0));
}

fn moved_skin(in: MovedIn, skin: SkinIn) -> VelocityOut {
    return velocity_out(
        model_now(in) * (skin_now(skin) * vec4<f32>(in.position, 1.0)),
        model_before(in) * (skin_before(skin) * vec4<f32>(in.position_before, 1.0)),
    );
}

// The hull pushed out as `outline.wgsl` pushes it. A line goes where the mesh
// under it went, so its motion is the vertex's own.
fn pushed(flat_out: VelocityOut, hull: HullIn, world_normal: vec3<f32>) -> VelocityOut {
    var out = flat_out;
    let screen = motion.clocks.zw;
    var width = hull.outline.x * (screen.y / 1080.0);
    if (hull.outline.z > 0.5 && hull.outline.y > 0.5) {
        width = width * hull.color.a;
    }
    let pixel_dir = (motion.raster * vec4<f32>(world_normal, 0.0)).xy * screen;
    let len = length(pixel_dir);
    if (len >= 1e-6) {
        let offset_ndc = (pixel_dir / len) * width * 2.0 / screen;
        out.clip_position = vec4<f32>(flat_out.clip_position.xy + offset_ndc * flat_out.clip_position.w, flat_out.clip_position.zw);
    }
    return out;
}

@vertex
fn vs_velocity(in: MovedIn) -> VelocityOut {
    return moved(in);
}

@vertex
fn vs_velocity_skin(in: MovedIn, skin: SkinIn) -> VelocityOut {
    return moved_skin(in, skin);
}

@vertex
fn vs_velocity_hull(in: MovedIn, hull: HullIn) -> VelocityOut {
    let turn = mat3x3<f32>(in.model_c0.xyz, in.model_c1.xyz, in.model_c2.xyz);
    return pushed(moved(in), hull, normalize(turn * hull.normal));
}

@vertex
fn vs_velocity_skin_hull(in: MovedIn, skin: SkinIn, hull: HullIn) -> VelocityOut {
    let turn = mat3x3<f32>(in.model_c0.xyz, in.model_c1.xyz, in.model_c2.xyz);
    let bent = skin_now(skin);
    let bend = mat3x3<f32>(bent[0].xyz, bent[1].xyz, bent[2].xyz);
    return pushed(moved_skin(in, skin), hull, normalize(turn * (bend * hull.normal)));
}
