// The motion vectors' crowd stages (concatenated after `velocity.wgsl`,
// `crowd_common.wgsl` and `crowd_placed.wgsl`): the units the main pass drew,
// through the same lists and the same matrices (`crowd_vs.wgsl`), each from
// where it stood on the last frame (`crowd_motion.wgsl`) in the pose it had.

@group(1) @binding(0) var<storage, read> placed_records: array<vec4<f32>>;
@group(1) @binding(1) var<uniform> crowd: CrowdParams;
@group(1) @binding(2) var<storage, read> list: array<u32>;
@group(1) @binding(3) var<storage, read> vat_frames: array<vec4<f32>>;
@group(2) @binding(0) var<storage, read> placed_before: array<vec4<f32>>;

struct CrowdIn {
    @location(0) position: vec3<f32>,
    @builtin(instance_index) instance: u32,
    @builtin(vertex_index) vertex: u32,
};

// `crowd_fetch`, on the last frame.
fn fetch_before(instance: u32) -> Placed {
    let first = placed_before[instance * 2u];
    let second = placed_before[instance * 2u + 1u];
    var placed: Placed;
    placed.position = first.xyz;
    placed.phase = first.w;
    placed.facing = second.xy;
    placed.speed = second.z;
    placed.state = second.w;
    placed.climb = 0.0;
    placed.alive = true;
    return placed;
}

// `crowd_model` and `vat_model` of `crowd_vs.wgsl`.
fn unit_model(placed: Placed) -> mat4x4<f32> {
    let wide = crowd.size.x;
    let tall = crowd.size.y;
    let hx = placed.facing.x;
    let hz = placed.facing.y;
    return mat4x4<f32>(
        vec4<f32>(hx * wide, 0.0, hz * wide, 0.0),
        vec4<f32>(0.0, tall, 0.0, 0.0),
        vec4<f32>(-hz * wide, 0.0, hx * wide, 0.0),
        vec4<f32>(placed.position.x, placed.position.y + crowd.inverse.w, placed.position.z, 1.0),
    );
}

fn animated_model(placed: Placed) -> mat4x4<f32> {
    let scale = crowd.size.x;
    let hx = placed.facing.x;
    let hz = placed.facing.y;
    return mat4x4<f32>(
        vec4<f32>(hz * scale, 0.0, -hx * scale, 0.0),
        vec4<f32>(0.0, scale, 0.0, 0.0),
        vec4<f32>(hx * scale, 0.0, hz * scale, 0.0),
        vec4<f32>(placed.position.x, placed.position.y + crowd.inverse.w, placed.position.z, 1.0),
    );
}

fn animated_position(frame: VatFrame, vertex: u32, vertices: u32) -> vec4<f32> {
    let first = (frame.first * vertices + vertex) * 2u;
    let second = (frame.second * vertices + vertex) * 2u;
    return vec4<f32>(mix(vat_frames[first].xyz, vat_frames[second].xyz, frame.blend), 1.0);
}

@vertex
fn vs_velocity_crowd(in: CrowdIn) -> VelocityOut {
    let instance = list[in.instance];
    let local = vec4<f32>(in.position, 1.0);
    return velocity_out(unit_model(crowd_fetch(instance)) * local, unit_model(fetch_before(instance)) * local);
}

fn animated(in: CrowdIn, vertices: u32) -> VelocityOut {
    let instance = list[in.instance];
    let placed = crowd_fetch(instance);
    let before = fetch_before(instance);
    return velocity_out(
        animated_model(placed) * animated_position(vat_frame_at(placed, crowd.camera.w), in.vertex, vertices),
        animated_model(before) * animated_position(vat_frame_at(before, motion.clocks.y), in.vertex, vertices),
    );
}

@vertex
fn vs_velocity_crowd_vat(in: CrowdIn) -> VelocityOut {
    return animated(in, crowd.vat.x);
}

@vertex
fn vs_velocity_crowd_vat_lod(in: CrowdIn) -> VelocityOut {
    return animated(in, crowd.act.y);
}

// A card, placed as `vs_impostor` places it: it goes where its unit went.
@vertex
fn vs_velocity_card(@builtin(vertex_index) vertex: u32, @builtin(instance_index) index: u32) -> VelocityOut {
    let instance = list[index];
    let placed = crowd_fetch(instance);
    let hx = placed.facing.x;
    let hz = placed.facing.y;
    var axis_x = vec3<f32>(hx, 0.0, hz);
    var axis_z = vec3<f32>(-hz, 0.0, hx);
    if (crowd.vat.x > 0u) {
        axis_x = vec3<f32>(hz, 0.0, -hx);
        axis_z = vec3<f32>(hx, 0.0, hz);
    }
    let center = placed.position + vec3<f32>(0.0, crowd.atlas.w, 0.0);
    let to_camera = normalize(crowd.camera.xyz - center);
    let yaw = atan2(dot(to_camera, axis_x), dot(to_camera, axis_z));
    let pitch = asin(clamp(to_camera.y, 0.0, 1.0));
    let forward = vec3<f32>(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch));
    let local_right = vec3<f32>(cos(yaw), 0.0, -sin(yaw));
    let local_up = cross(forward, local_right);
    let right = axis_x * local_right.x + axis_z * local_right.z;
    let up = axis_x * local_up.x + vec3<f32>(0.0, local_up.y, 0.0) + axis_z * local_up.z;
    let half = crowd.atlas.z;
    let reach = vec2<f32>(dot(abs(local_right), crowd.box.xyz), dot(abs(local_up), crowd.box.xyz));
    let extent = min(reach, vec2<f32>(half)) / half;
    var corners = array<vec2<f32>, 6>(
        vec2<f32>(-1.0, -1.0), vec2<f32>(1.0, -1.0), vec2<f32>(1.0, 1.0),
        vec2<f32>(-1.0, -1.0), vec2<f32>(1.0, 1.0), vec2<f32>(-1.0, 1.0),
    );
    let corner = corners[vertex % 6u] * extent;
    let world = center + (right * corner.x + up * corner.y) * half;
    let went = placed.position - fetch_before(instance).position;
    return velocity_out(vec4<f32>(world, 1.0), vec4<f32>(world - went, 1.0));
}
