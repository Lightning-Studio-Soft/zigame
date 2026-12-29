// The crowd's depth-only shadow stages (docs/SCALE.md -> "Drawing"): group 0
// is the shadow pass's light view-projection (the forward pipeline's own
// `shadow_bind_group`, a dynamic offset per pass), group 1 the crowd's group
// with the list the cull pass filled for THIS pass — a sun cascade's, or the
// point/spot lights'. A mesh unit's matrix is the main pass's, so the shadow
// is the unit's; a card past the impostor distance casts its quad (below)
// into every one of those maps.

struct ShadowUniforms {
    light_view_proj: mat4x4<f32>,
};

@group(0) @binding(0) var<uniform> shadow: ShadowUniforms;

@group(1) @binding(0) var<storage, read> placed_records: array<vec4<f32>>;
@group(1) @binding(1) var<uniform> crowd: CrowdParams;
@group(1) @binding(2) var<storage, read> list: array<u32>;
@group(1) @binding(3) var<storage, read> vat_frames: array<vec4<f32>>;

struct ShadowIn {
    @location(0) position: vec3<f32>,
    @builtin(instance_index) instance: u32,
    @builtin(vertex_index) vertex: u32,
};

// A unit's matrix for a centred primitive, as `crowd_model` in crowd_vs.wgsl has it.
fn crowd_shadow_model(placed: Placed) -> mat4x4<f32> {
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

@vertex
fn vs_crowd_shadow(in: ShadowIn) -> @builtin(position) vec4<f32> {
    let model = crowd_shadow_model(crowd_fetch(list[in.instance]));
    return shadow.light_view_proj * (model * vec4<f32>(in.position, 1.0));
}

// The same for a glTF character, as `vat_model` has it.
fn crowd_shadow_vat_model(placed: Placed) -> mat4x4<f32> {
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

// A vertex-animated caster of `vertices` a frame.
fn crowd_vat_shadow(in: ShadowIn, vertices: u32) -> vec4<f32> {
    let placed = crowd_fetch(list[in.instance]);
    let model = crowd_shadow_vat_model(placed);
    // The frames the main pass shows, blended the same way.
    let frame = vat_frame(placed);
    let first = vat_frames[(frame.first * vertices + in.vertex) * 2u].xyz;
    let second = vat_frames[(frame.second * vertices + in.vertex) * 2u].xyz;
    let position = mix(first, second, frame.blend);
    return shadow.light_view_proj * (model * vec4<f32>(position, 1.0));
}

@vertex
fn vs_crowd_shadow_vat(in: ShadowIn) -> @builtin(position) vec4<f32> {
    return crowd_vat_shadow(in, crowd.vat.x);
}

// The mid-distance mesh's shadow: its own vertices in its own frames.
@vertex
fn vs_crowd_shadow_vat_lod(in: ShadowIn) -> @builtin(position) vec4<f32> {
    return crowd_vat_shadow(in, crowd.act.y);
}

// ─── A card's shadow ────────────────────────────────────────────────────────
//
// Past the impostor distance a unit casts a quad: turned to the light, as wide
// and tall as the unit's box seen from the light, and pushed away from the
// light just past every point of the unit's own card — so a card never
// shadows itself, and no further, so the shadow still starts at the unit's
// feet (pushed a whole half size, a quad under a high sun stood below the
// ground next to its unit and shaded only a sliver beyond it). Depth only, no
// fragment stage: four corners where a mesh caster was its whole vertex
// count, and early depth testing kept (an alpha-tested card in a dense
// swarm's shadow map was all overdraw: 4.3 ms a million casters).
//
// The pass's matrix says which light it is. An orthographic one (a sun
// cascade) has clip w = 1 everywhere: the light comes from where its depth
// shrinks. A perspective one (a point light's cube face, a spot) has its eye
// where clip x, y and w all vanish: the quad turns to that point, and grows
// by how much further from it than the unit it stands, so seen from the light
// it covers what the unit covers.

@vertex
fn vs_card_shadow(@builtin(vertex_index) vertex: u32, @builtin(instance_index) instance: u32) -> @builtin(position) vec4<f32> {
    let placed = crowd_fetch(list[instance]);
    let hx = placed.facing.x;
    let hz = placed.facing.y;
    var axis_x = vec3<f32>(hx, 0.0, hz);
    var axis_z = vec3<f32>(-hz, 0.0, hx);
    if (crowd.vat.x > 0u) {
        axis_x = vec3<f32>(hz, 0.0, -hx);
        axis_z = vec3<f32>(hx, 0.0, hz);
    }
    let matrix = shadow.light_view_proj;
    let unit_center = placed.position + vec3<f32>(0.0, crowd.atlas.w, 0.0);
    let half = crowd.atlas.z;
    let row_w = vec4<f32>(matrix[0].w, matrix[1].w, matrix[2].w, matrix[3].w);
    var to_light: vec3<f32>;
    var light_distance = 0.0;
    if (dot(row_w.xyz, row_w.xyz) < 1e-12) {
        let depth_grows = vec3<f32>(matrix[0].z, matrix[1].z, matrix[2].z);
        to_light = -normalize(depth_grows);
    } else {
        let row_x = vec4<f32>(matrix[0].x, matrix[1].x, matrix[2].x, matrix[3].x);
        let row_y = vec4<f32>(matrix[0].y, matrix[1].y, matrix[2].y, matrix[3].y);
        let across = cross(row_y.xyz, row_w.xyz);
        let eye = -(row_x.w * across + row_y.w * cross(row_w.xyz, row_x.xyz) + row_w.w * cross(row_x.xyz, row_y.xyz)) / dot(row_x.xyz, across);
        let offset = eye - unit_center;
        light_distance = max(length(offset), 1e-4);
        to_light = offset / light_distance;
    }

    // The unit's own card, as `vs_impostor` stands it: facing the camera
    // (from below, a side cell), as big as the unit's box seen that way. How
    // far its corners reach along the light is how far the quad steps back.
    let to_camera = normalize(crowd.camera.xyz - unit_center);
    let yaw = atan2(dot(to_camera, axis_x), dot(to_camera, axis_z));
    let pitch = asin(clamp(to_camera.y, 0.0, 1.0));
    let card_forward = vec3<f32>(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch));
    let card_local_right = vec3<f32>(cos(yaw), 0.0, -sin(yaw));
    let card_local_up = cross(card_forward, card_local_right);
    let card_reach = min(vec2<f32>(dot(abs(card_local_right), crowd.box.xyz), dot(abs(card_local_up), crowd.box.xyz)), vec2<f32>(half));
    let card_right = axis_x * card_local_right.x + axis_z * card_local_right.z;
    let card_up = axis_x * card_local_up.x + vec3<f32>(0.0, card_local_up.y, 0.0) + axis_z * card_local_up.z;
    let push = abs(dot(card_right, to_light)) * card_reach.x + abs(dot(card_up, to_light)) * card_reach.y + half * 0.05;
    // Seen from a point light the quad, further away, must be bigger.
    var grow = 1.0;
    if (light_distance > 0.0) {
        grow = (light_distance + push) / max(light_distance, half);
    }

    // The light in the unit's frame, and the quad's axes there.
    let local_light = vec3<f32>(dot(to_light, axis_x), to_light.y, dot(to_light, axis_z));
    var local_right = cross(vec3<f32>(0.0, 1.0, 0.0), local_light);
    if (dot(local_right, local_right) < 1e-6) {
        local_right = vec3<f32>(1.0, 0.0, 0.0);
    }
    local_right = normalize(local_right);
    let local_up = cross(local_light, local_right);
    // The box's outline from the light, along each quad axis.
    let box = crowd.box.xyz;
    let across_box = dot(abs(local_right), box);
    let along_box = dot(abs(local_up), box);
    let right = axis_x * local_right.x + vec3<f32>(0.0, local_right.y, 0.0) + axis_z * local_right.z;
    let up = axis_x * local_up.x + vec3<f32>(0.0, local_up.y, 0.0) + axis_z * local_up.z;
    var corners = array<vec2<f32>, 6>(
        vec2<f32>(-1.0, -1.0), vec2<f32>(1.0, -1.0), vec2<f32>(1.0, 1.0),
        vec2<f32>(-1.0, -1.0), vec2<f32>(1.0, 1.0), vec2<f32>(-1.0, 1.0),
    );
    let corner = corners[vertex % 6u];
    let center = unit_center - to_light * push;
    let world = center + right * (corner.x * across_box * grow) + up * (corner.y * along_box * grow);
    return shadow.light_view_proj * vec4<f32>(world, 1.0);
}
