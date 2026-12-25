// How straight on every pixel's surface is seen, and which way it looks
// (docs/EFFECTS.md -> "How it runs"): what is soft fades by how far off the
// surface behind it is straight on, for along the line of sight ground seen
// from low above is many times as far, and a fire standing on it would end
// there in a straight line. Worked out once for each pixel, not once for every
// puff that lies over it.
// `effects_common.wgsl` is in front; whoever comes after names `look` and
// `depth_map`.

@vertex
fn vs_all(@builtin(vertex_index) vertex: u32) -> @builtin(position) vec4<f32> {
    return vec4<f32>(f32(i32(vertex & 1u) * 4 - 1), f32(i32(vertex >> 1u) * 4 - 1), 0.0, 1.0);
}

fn depth_at(pixel: vec2<i32>) -> f32 {
    return textureLoad(depth_map, clamp(pixel, vec2<i32>(0), vec2<i32>(look.size.xy) - 1), 0);
}

// The flat surface a pixel shows: its depth there, and how much more that is a
// pixel to the right and a pixel down. (What a depth buffer holds is straight
// across anything flat, so it goes on past the pixel too.)
struct Flat {
    here: f32,
    right: f32,
    down: f32,
};

// The step to the neighbour on the same surface: of the two, the smaller one,
// and at the picture's edge the one there is.
fn step_at(pixel: vec2<i32>, here: f32, way: vec2<i32>) -> f32 {
    let before = here - depth_at(pixel - way);
    let after = depth_at(pixel + way) - here;
    if (any(pixel + way >= vec2<i32>(look.size.xy))) {
        return before;
    }
    if (any(pixel < way)) {
        return after;
    }
    return select(after, before, abs(before) < abs(after));
}

fn flat_at(pixel: vec2<i32>) -> Flat {
    let here = depth_at(pixel);
    return Flat(here, step_at(pixel, here, vec2<i32>(1, 0)), step_at(pixel, here, vec2<i32>(0, 1)));
}

// First how straight on: 1 is face to face, 0 along it, written down as its
// root, for what is seen from low above needs the finer steps. Then the way it
// looks, out of whatever it is of: to the camera's right, up and away from the
// camera, from 0 to 1.
fn facing_of(surface: Flat, pixel: vec2<i32>) -> vec4<f32> {
    // A pixel to the right and one up, a metre away.
    let side = 2.0 * look.reach.xy / look.size.xy;
    if (look.eye.w > 0.5) {
        // One over the metres is as straight across it as the depth is: how
        // that changes is which way the surface looks.
        let line = (vec2<f32>(pixel) + 0.5 - 0.5 * look.size.xy) * vec2<f32>(side.x, -side.y);
        let near = (surface.here - look.size.z) / look.size.w;
        let slope = vec2<f32>(surface.right, -surface.down) / (look.size.w * side);
        let way = vec3<f32>(slope, near - dot(slope, line));
        let long = max(length(way), 1e-20);
        return vec4<f32>(sqrt(saturate(abs(near) / long)), 0.5 - way / long * 0.5);
    }
    let slope = vec2<f32>(surface.right, -surface.down) / (look.size.z * side);
    let long = length(vec3<f32>(slope, 1.0));
    return vec4<f32>(sqrt(saturate(1.0 / long)), vec3<f32>(slope, -1.0) / long * 0.5 + 0.5);
}
