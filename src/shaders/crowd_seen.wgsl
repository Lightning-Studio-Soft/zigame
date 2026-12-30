// What the camera sees of a crowd, for the picture of the light that has bounced
// (docs/RENDERING.md → "The picture of the light", `gpu/light_depth.zig`): its depth and the way it
// faces, as light_depth.wgsl writes them of everything else.
//
// Concatenated after crowd_shadow.wgsl, whose groups and matrices it has (group 0 the camera's
// matrix, group 1 the crowd's with the list of the main pass), and light_faces.wgsl. The normals
// are turned as crowd_vs.wgsl turns them.

struct CrowdSeenIn {
    @location(0) position: vec3<f32>,
    @location(1) normal: vec3<f32>,
    @builtin(instance_index) instance: u32,
    @builtin(vertex_index) vertex: u32,
};

struct CrowdSeenOut {
    @builtin(position) @invariant clip_position: vec4<f32>,
    @location(0) normal: vec3<f32>,
    // Where it is as seen from the unit's feet (light_depth.wgsl).
    @location(1) place: vec3<f32>,
};

fn crowd_seen(model: mat4x4<f32>, position: vec3<f32>, normal: vec3<f32>) -> CrowdSeenOut {
    var out: CrowdSeenOut;
    out.clip_position = shadow.light_view_proj * (model * vec4<f32>(position, 1.0));
    out.normal = normal;
    out.place = (model * vec4<f32>(position, 0.0)).xyz;
    return out;
}

@vertex
fn vs_crowd_seen(in: CrowdSeenIn) -> CrowdSeenOut {
    let placed = crowd_fetch(list[in.instance]);
    let model = crowd_shadow_model(placed);
    // The rotation over the scale's inverse.
    let across = crowd.inverse.x;
    let turned = vec3<f32>(
        (placed.facing.x * in.normal.x - placed.facing.y * in.normal.z) * across,
        in.normal.y * crowd.inverse.y,
        (placed.facing.y * in.normal.x + placed.facing.x * in.normal.z) * across,
    );
    return crowd_seen(model, in.position, turned);
}

// A vertex-animated unit of `vertices` a frame.
fn crowd_vat_seen(in: CrowdSeenIn, vertices: u32) -> CrowdSeenOut {
    let placed = crowd_fetch(list[in.instance]);
    let model = crowd_shadow_vat_model(placed);
    let frame = vat_frame(placed);
    let first = (frame.first * vertices + in.vertex) * 2u;
    let second = (frame.second * vertices + in.vertex) * 2u;
    let position = mix(vat_frames[first].xyz, vat_frames[second].xyz, frame.blend);
    let normal = mix(vat_frames[first + 1u].xyz, vat_frames[second + 1u].xyz, frame.blend);
    return crowd_seen(model, position, (model * vec4<f32>(normal, 0.0)).xyz);
}

@vertex
fn vs_crowd_seen_vat(in: CrowdSeenIn) -> CrowdSeenOut {
    return crowd_vat_seen(in, crowd.vat.x);
}

@vertex
fn vs_crowd_seen_vat_lod(in: CrowdSeenIn) -> CrowdSeenOut {
    return crowd_vat_seen(in, crowd.act.y);
}

@fragment
fn fs_crowd_seen(in: CrowdSeenOut) -> @location(0) u32 {
    return probe_faces_pack(in.normal, cross(dpdx(in.place), dpdy(in.place)));
}
