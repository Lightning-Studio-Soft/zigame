// Where what a finished picture shows is, from the picture's own depth. For the passes that
// look around in it (shadow_contact.wgsl, light_contact.wgsl), which bind `contact_depth` and
// `contact` themselves.
//
// Every place is counted from the camera, on the rays of `environment/air.zig`'s
// `Rays`: out of the camera's whole inverse a surface is centimetres off once the
// camera is some hundred metres from zero.

struct ContactFrame {
    // The camera turned as it is and standing at zero.
    view_proj: mat4x4<f32>,
    // .xyz the camera, .w 1 when all rays go its way (orthographic).
    eye: vec4<f32>,
    // .xyz the way the camera looks.
    forward: vec4<f32>,
    // .xyz in the middle of the picture, and what a whole NDC x and y add to it.
    ray_middle: vec4<f32>,
    ray_across: vec4<f32>,
    ray_up: vec4<f32>,
    // .xy what a depth is made of, .z how far a shadow reaches, in metres. For the light that has
    // bounced (light_contact.wgsl), .z how many pixels wide one of its texels is, and .w how far
    // around it a surface is closed in.
    depths: vec4<f32>,
    // .xy the target's size in pixels. For the light that has bounced, .z 1 where only every other
    // texel asks for it, and .w on how many ways one looks around that has nobody to share with.
    screen: vec4<f32>,
};

@vertex
fn vs_contact(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    let corner = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u));
    return vec4<f32>(corner * 2.0 - 1.0, 0.0, 1.0);
}

fn contact_depth_at(pixel: vec2<i32>) -> f32 {
    return textureLoad(contact_depth, clamp(pixel, vec2<i32>(0), vec2<i32>(contact.screen.xy) - 1), 0);
}

/// How deep the picture is where it holds `depth`, in metres along the camera's way.
fn contact_metres(depth: f32) -> f32 {
    if (contact.eye.w > 0.5) {
        return (contact.depths.y - depth) / contact.depths.x;
    }
    return contact.depths.y / (depth + contact.depths.x);
}

/// From the camera to what a pixel shows.
fn contact_place(pixel: vec2<i32>, depth: f32) -> vec3<f32> {
    let at = (vec2<f32>(pixel) + 0.5) / contact.screen.xy;
    let ray = contact.ray_middle.xyz + contact.ray_across.xyz * (at.x * 2.0 - 1.0) + contact.ray_up.xyz * (1.0 - at.y * 2.0);
    let metres = contact_metres(depth);
    if (contact.eye.w > 0.5) {
        return ray + contact.forward.xyz * metres;
    }
    return ray * metres;
}

/// From one pixel to the next, on the side that is the same surface.
fn contact_step(pixel: vec2<i32>, depth: f32, place: vec3<f32>, by: vec2<i32>) -> vec3<f32> {
    let after = contact_depth_at(pixel + by);
    let before = contact_depth_at(pixel - by);
    if (abs(after - depth) <= abs(before - depth)) {
        return contact_place(pixel + by, after) - place;
    }
    return place - contact_place(pixel - by, before);
}

/// The light `aces_filmic` makes `shown` of.
fn contact_light(shown: vec3<f32>) -> vec3<f32> {
    let square = 2.51 - 2.43 * shown;
    let linear = 0.03 - 0.59 * shown;
    return (sqrt(linear * linear + 4.0 * square * 0.14 * shown) - linear) / (2.0 * square);
}
